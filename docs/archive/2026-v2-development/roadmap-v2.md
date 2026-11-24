# Roadmap ejecutable de ExAgent v2.0.0

**2026-11-22 — 2.4.0 con ReqLLM 1.31.0 y aceptación real con Luna.**
El TAR actualizado tiene SHA-256
`5228ddb96842318be7f61427208eba0f53b894108749ecd76badcd247b0f7a7c`.
Pasaron 2.452 pruebas de ExAgent (31 exclusiones offline), 24 de ChatApp
en ambos runtimes y la integración con PostgreSQL, LiveView y Oban. ChatApp
registró los 35 escenarios con éxito en varias tandas de OpenRouter. El 32
probó dos conexiones al mismo modelo. El 27 necesitó aclarar en las
instrucciones de la herramienta delegada cómo enviar sus argumentos vacíos.
El 24 dio `invalid_record` al reanudar en la primera ejecución y pasó en
dos bases nuevas. Sigue abierta la causa de ese primer fallo. Los recibos
por intento están en `.exagent-local/releases/2.4.0-candidate-v2.3-base/acceptance/`.

**2026-11-22 — primera candidata local, previa a la actualización de Hex.**
El árbol hermano `../exAgent-2.4` parte de `v2.3.0` para conservar los
contratos publicados. Incluye bandeja de aprobaciones, decisión ligada a
la solicitud mostrada, memoria de creación exclusiva, consulta de Jobs por
estado y evaluación por resultado de herramienta. Conserva ReqLLM 1.30 y
actualiza JSV e IDNA. El desarrollo más amplio con ReqLLM 1.31 continúa
en este checkout. El rechazo de solicitudes editadas también se aplicó aquí.

En el árbol de la minor pasaron 2.451 pruebas, con 31 exclusiones offline,
y los controles de documentación, enlaces, empaquetado y aislamiento. El TAR
instalado por ChatApp coincide con el de la suite. En el consumidor pasaron
24 pruebas tanto con Elixir 1.18.4/OTP 28 como con 1.20.0/OTP 29, más los
cuatro escenarios complejos con PostgreSQL 17.4 en OTP 29. Un envío pausado
por el TAR público 2.3.0 se recuperó en la minor en ambos runtimes. En
Chromium, aprobar y volver a entregar produjo una única nota en SQL; denegar
conservó cero tras la recarga. Los ensayos utilizaron modelos deterministas.

Artefacto local `.exagent-local/releases/2.4.0-candidate-v2.3-base/exagent-2.4.0.tar`,
SHA-256 `f1006309ca131207080946b65548ac3f1dfa49a2ba8089072fc8ab78a8c086b0`.
Evidencia en `.exagent-local/checks/20261122T191155Z-4039449`, movida
desde el árbol de la minor. Fuentes sin commit, sin etiqueta ni publicación.

**2026-11-22 — Jobs y Eval desde la aplicación consumidora exAgentTest.**
Dos pruebas de ChatApp cubren la correlación entre el ID de un trabajo, su
notificación y la consulta tras perder el store volátil, y la detección de
una regresión cuando el agente acierta una suma pero omite la herramienta
requerida. Pasaron las 24 pruebas habituales de Phoenix con modelo local y
35 exclusiones de perfiles específicos. Evidencia en el consumidor,
`test/e2e/jobs_and_eval_test.exs` y `E2E-RESULTS.md`.

**2026-11-22 — recuperación probada desde el consumidor Phoenix exAgentTest.**
La aplicación compiló el checkout local con ReqLLM 1.31.0. Pasaron sus
22 pruebas habituales y los cuatro escenarios complejos con PostgreSQL 17.4
privado y modelo determinista. Tras reiniciar la VM y la base, una segunda
creación mediante la herramienta de memoria devolvió el conflicto al agente,
la precarga conservó la nota original y el otro pedido siguió vacío. El caso
de pago con acuse perdido registró un único efecto SQL. Los cuatro escenarios
terminaron en 82,9 s. El consumidor conserva el detalle en `E2E-RESULTS.md`.

**2026-11-22 — verificación integrada de memoria y almacenamiento PostgreSQL.**
El listado de snapshots sin namespace, la creación de archivos sin sobrescritura
y el rechazo de versiones fuera de `bigint` se probaron juntos. En Elixir
1.20.0 y OTP 29 pasaron 2.955 pruebas con 36 exclusiones offline. Las nueve
particiones terminaron en 241 s. Pasaron el formato, el harness, ExDoc, los
enlaces y el aislamiento del paquete. El TAR final coincidió byte a byte con
el de la captura probada (SHA-256 `0fd65b13b785`, prefijo).

Una aplicación limpia compiló ese TAR con Elixir 1.18.4 y OTP 28. Pasaron
80 pruebas de memoria, snapshots y continuaciones, incluidas 13 contra
PostgreSQL 17.4 en un socket Unix privado. La compilación emitió 15 avisos
de charlists en la dependencia `toml`. Los registros previos a esta anotación
están en `.exagent-local/checks/20261122T160429Z-3276165/`.

**2026-11-22 — clasificar como conflicto una versión de memoria imposible en PostgreSQL.**
En PostgreSQL 17.4, reemplazar o borrar una fila con el primer entero
superior al máximo de `bigint` lanzaba `DBConnection.EncodeError`. También
ocurría con una versión real emitida por ETS. Ahora el callback devuelve
`{:error, :conflict}` antes de codificar los archivos o consultar el Repo.
El máximo representable sí llega al Repo y sus errores se propagan.
Se verificó que el rechazo conserva el contenido y la versión de una fila
existente y deja ausente un scope que todavía no se creó.

En OTP 29 pasaron 53 pruebas offline de memoria y cinco del adaptador con
PostgreSQL 17.4 aislado. En Elixir 1.18.4 y OTP 28 pasaron las mismas
58 pruebas con los módulos de memoria actualizados.

**2026-11-22 — crear archivos de memoria sin sobrescribir al primer escritor.**
Dos agentes podían ver ausente el mismo nombre en NFC y NFD y sustituir
el contenido al crearlo. Tras la revisión, la política opcional
`overwrite_on_create: false` exige que el nombre siga libre después de
un conflicto CAS. Un conflicto forzado conservó el contenido del primer
escritor. En un run con dos creaciones en el mismo turno, el modelo recibió
el rechazo de la segunda. El archivo vacío también se conserva sin avanzar
su versión. Las huellas de las herramientas existentes se mantuvieron.

Pasaron 58 pruebas offline de memoria y recuperación en OTP 29. En OTP 28
pasaron las 52 pruebas de memoria con los módulos actualizados. Las cuatro
pruebas del backend de memoria pasaron en PostgreSQL 17.4 aislado por
socket Unix, incluida la creación concurrente sobre la misma ruta.

**2026-11-22 — reducir la transferencia del listado público sin namespace en PostgreSQL.**
Con un snapshot visible y 32 reservados, el Repo devolvía 33 filas con
1.046.109 bytes en la columna `data`. Tras la revisión y el filtro SQL,
la misma consulta devolvió una fila y 623 bytes. Se verificaron los IDs
vacíos, cortos, multibyte y parecidos al prefijo, las filas ilegibles o con
ID incoherente y el acceso a snapshots reservados mediante el callback físico.

Pasaron 59 pruebas offline en OTP 29. Con PostgreSQL 17.4 aislado por
socket Unix pasaron las ocho pruebas del adaptador de agentes y sesiones
tanto en OTP 29 como en Elixir 1.18.4 y OTP 28 con los módulos actualizados.
La medición corresponde al contenido entregado por el Repo.

**2026-11-22 — verificación integrada de Eval, Jobs y listados ETS.**
Pasaron 2.950 pruebas con 33 exclusiones offline en Elixir 1.20.0 y
OTP 29. Las nueve particiones terminaron en 241 s. Pasaron también el
formato, el harness, ExDoc, los enlaces y el aislamiento del paquete.
El TAR final coincide byte a byte con el de la captura probada
(SHA-256 `94ea91d2a0e7`, prefijo).

Un consumidor limpio compiló ese TAR con Elixir 1.18.4 y OTP 28.
Pasaron 181 pruebas de Eval, Jobs, Store, namespaces y continuaciones.
Las trazas de ambos listados ETS contaron una decodificación propia y
cero ajenas con 256 snapshots de otro espacio. La compilación emitió
15 avisos de charlists en la dependencia `toml`. Los recibos anteriores
a esta anotación están en `.exagent-local/checks/20261122T153922Z-3152993/`.

**2026-11-22 — aislar el listado ETS sin namespace de las filas reservadas.**
La consulta pública devolvía un snapshot y decodificaba 256 ajenos. Un
valor ilegible bajo una clave reservada interrumpía la lectura. Tras la
revisión, ETS selecciona las filas visibles antes de leer su contenido.
La traza pasó de 257 decodificaciones a una y la mediana de once consultas
locales pasó de 39,4 ms a 71 µs con 32 kB de metadatos por fila ajena.
Las regresiones verificaron IDs vacíos y cortos, las cuatro clases de tabla,
la multiplicidad de los objetos y el acceso físico de adaptadores propios.

Pasaron 64 pruebas offline de Store, namespaces, continuaciones y
checkpoints en OTP 29. En Elixir 1.18.4 y OTP 28 pasaron las 16 pruebas
de Store con los módulos actualizados en el consumidor local.

**2026-11-22 — evitar que los snapshots ajenos ralenticen o interrumpan el listado ETS.**
Con un snapshot visible y 256 ajenos con 32 kB de metadatos cada uno,
la traza contó 258 decodificaciones antes y una después. La mediana de
once consultas locales pasó de 40,9 ms a 81 µs en OTP 29. La selección
aún puede recorrer claves de la tabla. Otra sonda comprobó que una fila
ajena con datos ilegibles provocaba `ArgumentError`; la regresión devuelve
el snapshot visible aun con esa fila presente.

Pasaron 43 pruebas offline de Store, namespaces y continuaciones en OTP 29.
En Elixir 1.18.4 y OTP 28 pasaron las 14 pruebas de Store con los dos
módulos actualizados en el consumidor local.

**2026-11-22 — filtrar los trabajos por estado y limitar la respuesta.**
Con 256 trabajos terminados y uno activo, la consulta sin filtros devolvió
257 filas que referenciaban 15.360.660 bytes de resultados. La consulta
local por estado devolvió una fila con cero bytes de resultado. Tras la
revisión, el filtro se aplica antes del límite y los nodos remotos siguen
usando el mensaje anterior. Una prueba entre dos nodos con el servidor
de Jobs de v2.3.0 verificó el acceso por PID y por nombre registrado,
el límite cero y que el trabajo activo siguiera en ejecución.

Pasaron las 54 pruebas de Jobs en OTP 29. Un consumidor limpio compiló
el TAR con Elixir 1.18.4 y OTP 28 y pasó 136 pruebas de Jobs y Eval,
incluidas las consultas nuevas. El único aviso de compilación repetido
fue el de charlists en la dependencia `toml` (15 apariciones).

**2026-11-22 — subtotal y cobertura de llamadas a herramientas en Eval.**
Los intentos conservaban sus contadores individuales, pero el resumen
omitía las herramientas. Tras la revisión, `tool_calls` suma las reservas
declaradas y `tool_call_coverage` indica cuántos intentos aportaron un
contador válido. Un intento con una reserva denegada, un fallo con dos
reservas y otro sin datos dieron tres con cobertura parcial. La función
denegada nunca se ejecutó. En una delegación real se contabilizaron dos
reservas, una del padre y otra del hijo.

Pasaron 113 pruebas offline de Eval y ámbitos en OTP 29. Las 82 pruebas
de Eval pasaron en Elixir 1.18.4 y OTP 28 con el módulo de informe
actualizado en el consumidor local.

**2026-11-22 — verificación integrada de admisión y persistencia de modelos.**
En Elixir 1.20.0 y OTP 29 pasaron 2.940 pruebas con 33 exclusiones offline.
Las nueve particiones terminaron en 241 s. Pasaron el formato, el harness,
ExDoc, los enlaces y el aislamiento del paquete. El TAR final coincidió
byte a byte con el de la captura probada (SHA-256 `2645e405aa58`, prefijo).

Un consumidor limpio compiló ese TAR con Elixir 1.18.4 y OTP 28. Pasaron
123 pruebas de Fallback, servidor, contadores y recuperación, más la
regresión que reutiliza el identificador de un delegado tras un fallo de
captura. El build emitió 15 avisos de charlists en la dependencia `toml`.
Los recibos anteriores a esta anotación quedan en
`.exagent-local/checks/20261122T151131Z-3029447/`, incluido `consumer-otp28/`.

**2026-11-22 — reintentar tras un fallo del codec de modelo.**
La sonda de guardado dejó el registro intacto, pero un `throw` detuvo el
writer y el paso devolvió `:continuation_owner_lost`. Tras la revisión,
`Frame` convierte los fallos del callback en errores de captura o carga.
Un delegado cuya captura falla antes de escribir libera su identificador
en el ámbito. La regresión repitió la captura con el mismo identificador.
Otro paso completó su ejecución con el mismo writer al recuperarse el codec.
También se comprobaron la cancelación antes de crear el registro, el
reinicio del servidor, la reconciliación y la precedencia de un frame inválido.

Pasaron 159 pruebas offline en OTP 29. En Elixir 1.18.4 y OTP 28 pasaron
las 31 pruebas de persistencia de pasos con los módulos `Frame` y `Writer`
actualizados en el consumidor local.

**2026-11-22 — conservar el writer cuando falla la identidad de un modelo.**
En una composición persistida, un `throw` desde `model_name/1` producía
`:continuation_owner_lost` y terminaba el writer. Tras la revisión se
contienen los fallos de ambos callbacks de identidad al abrir el ámbito.
La regresión conservó el registro íntegro y permitió ejecutar el mismo
paso con el mismo writer una vez recuperado el adaptador. En la sonda de
delegación, un `exit` desde `system/1` dejó un registro válido con las tres
peticiones anteriores y ningún nodo para el delegado rechazado.

Pasaron 133 pruebas offline en OTP 29 y la sonda de delegación. Pasaron
también las seis pruebas de contadores y persistencia en Elixir 1.18.4 y
OTP 28, cargando el módulo de ámbito actualizado en el consumidor anterior.
Los callbacks de identidad siguen siendo síncronos.

**2026-11-22 — unificar el diagnóstico de Fallback al admitir el run.**
Una sonda offline comparó cinco árboles en petición directa, `run/3` y
`run_stream/3`. Con el primer candidato inválido, los agentes fallaban
en `system/1`. Con el segundo inválido, contaban una petición.
Tras la revisión, la apertura del ámbito comprueba el árbol antes de
consultar su identidad. En ambos modos se identifica la opción inválida
con cero peticiones. La regresión del paso persistido comprobó tanto
el preflight explícito como el rechazo al adjuntar el paso al writer,
la liberación de la reserva y la conservación del árbol de ejecución.

Pasaron 137 pruebas offline de Fallback, ámbitos, composición, delegación,
recuperación y streaming en OTP 29. Un consumidor limpio compiló el TAR
con Elixir 1.18.4 y OTP 28 y pasó las 51 pruebas de Fallback.

**2026-11-22 — verificación integrada de herramientas y Fallback.**
Pasaron 2.934 pruebas en Elixir 1.20.0 y OTP 29, con 33 exclusiones
offline. Las nueve particiones terminaron en 241 s. Pasaron también
el formato, el harness, ExDoc, los enlaces y el aislamiento del paquete.
El TAR final coincidió byte a byte con el de la captura probada
(SHA-256 `690b8f02b68d`, prefijo).

Un consumidor limpio compiló ese TAR con Elixir 1.18.4 y OTP 28. Las
95 pruebas de Fallback, Tool.Search, RepeatGuard y OutputLimit pasaron,
incluido el cambio al respaldo tras un fallo transitorio del primario.
La compilación emitió 15 avisos de charlists en la dependencia `toml`.
El recibo anterior a esta anotación queda en
`.exagent-local/checks/20261122T112746Z-1083635/`.

**2026-11-22 — detectar respaldos no ejecutables antes de llamar al primario.**
En la sonda original, el primario devolvía 503 y la ficha de catálogo
configurada como respaldo producía `UndefinedFunctionError`. Tras revisión,
Fallback comprueba los callbacks obligatorios de todo el árbol. En la
regresión, el rechazo ocurrió antes de cualquier validación de historial o
intento del primario. Los estados de modelo no ejecutables devueltos durante
un intento tampoco reemplazaron al modelo que el host podía seguir usando.

Pasaron 77 pruebas offline de Fallback, recuperación y timeouts en OTP 29.
En OTP 28 se verificó el rechazo de una ficha anidada en petición normal,
streaming y validación explícita del historial, con cero llamadas al primario.

**2026-11-22 — plazo compartido al seleccionar el modelo de respaldo.**
Con el plazo ya vencido, una petición ejecutaba cuatro validadores y
devolvía un error de compatibilidad de historial. Tras revisión, las
peticiones buffered y streaming terminan en timeout antes del primer
validador. Si el plazo se agota en el grupo anidado tras un 503 del
primario, se conservan el 503 y el estado que devolvió ese modelo.
La validación explícita durante la restauración sigue comprobando los
candidatos. Una comprobación que ya está en curso puede terminar.

Pasaron 75 pruebas offline de Fallback, recuperación del modelo y
timeouts de ReqLLM en OTP 29. En OTP 28, la sonda con el módulo
actualizado comprobó ambos modos de petición y la validación explícita.

**2026-11-22 — pistas de recuperación que exceden la vista de OutputLimit.**
Los recuentos de bytes coincidieron en 12 combinaciones de límite y
posición de corte UTF-8. La regresión reprodujo en cambio un ID de
recuperación incompleto y cero bytes de vista previa. Tras revisión, una
pista que excede el espacio disponible deja exactamente los mismos bytes
que una pista ausente. La prueba conserva también una pista multibyte
que cabe justo y descarta la que excede el límite por un byte.

Pasaron 202 pruebas offline de límites, búsqueda, Jobs, Eval y validadores
en OTP 29. En OTP 28 pasaron las 14 de OutputLimit compilando el módulo
actualizado sobre el consumidor del TAR anterior. El changelog registra
la incompatibilidad con el prefijo de pista que mostraba 2.3.0.

**2026-11-22 — excepciones por nombre con un catálogo que cambia.**
Una lista construida para excluir `job_status` dejaba una herramienta
incorporada después fuera de los avisos de repetición y del límite de
salida. Tras revisión, ambas capacidades admiten `tools: {:except, names}`.
En la prueba, los sondeos quedaron fuera del aviso incluso tras recargar
el historial. Otra ejecución conservó el resultado estructurado de
`discover` y solo la herramienta añadida activó `:on_truncate`.

Pasaron 58 pruebas offline en OTP 29. En Elixir 1.18.4 y OTP 28 se compiló
el TAR y pasaron sus 45 pruebas de selección, búsqueda, avisos y límites
de salida. Evidencia en `/var/tmp/exagent-tool-filter.5bD1ei`.

**2026-11-22 — identificar repeticiones en un lote de herramientas.**
Cuatro búsquedas de dos ciudades generaban dos recuentos iguales
para la misma herramienta en el aviso al modelo. Tras revisión, el aviso
indica la última posición de cada grupo ambiguo. En el lote París, Lima,
Lima, París señaló las llamadas 4 y 3. La prueba comprobó también el
ordinal con llamadas no vigiladas y argumentos inválidos, y la igualdad
del texto cuando los argumentos resultan equivalentes.

Pasaron 58 pruebas offline de RepeatGuard, compactación y ejecución de
herramientas en OTP 29. En OTP 28 pasaron las nueve pruebas del guard
compilando el módulo actualizado sobre el consumidor del último TAR.

**2026-11-22 — encontrar herramientas con palabras Unicode.**
El buscador omitía `última` al indexar el argumento `fechaÚltimaCompra`
y devolvía cero herramientas al buscar la palabra hindi `खोज` en una
descripción que la contenía. Tras revisión, ambas búsquedas encuentran
la herramienta. La prueba de ejecución comprobó que la herramienta
aparecía en el turno siguiente y se podía llamar, tanto con el resultado
estructurado como con una proyección a texto que obliga a repetir la consulta.

Pasaron las 33 pruebas offline de búsqueda y límites de salida en OTP 29.
En OTP 28 pasaron las 20 de búsqueda compilando el módulo actualizado
en memoria sobre el consumidor del último TAR. Las capacidades
construidas antes de actualizar conservan sus palabras anteriores hasta
que el host las reconstruya.

**2026-11-22 — verificación integrada de Eval, memoria y Jobs.**
En Elixir 1.20.0 y OTP 29, `bin/check --partitions 9` verificó 2.922
pruebas con 33 exclusiones offline. Las nueve particiones terminaron en
241 s. Pasaron también la compilación estricta, las sondas del harness,
los 22 ejemplos y pruebas de documentación, ExDoc, los enlaces y el
aislamiento del paquete. El TAR de la captura probada y el TAR final
coincidieron byte a byte (SHA-256 `f4f9e59a5357`, prefijo).

Un consumidor temporal compiló ese TAR en Elixir 1.18.4 y OTP 28 con
dependencias locales. Recuperó el ID de una pausa y la cobertura parcial
de peticiones, ejecutó desde la guía empaquetada la prioridad de memoria
y el rechazo de un borrador obsoleto, y comprobó el plazo y la expulsión
FIFO de Jobs. La dependencia `toml` emitió 15 avisos de compilación en
ese entorno. El recibo anterior a esta anotación queda en
`.exagent-local/checks/20261122T104950Z-926444`, con la sonda de
consumidor en `otp28/consumer/verify.exs`.

**2026-11-22 — coste de conservar historiales grandes de Jobs.**
Cada finalización recorría la cola para contar los trabajos terminados.
Tras revisión, el gestor calcula cuántos debe retener con sus mapas de
trabajos totales y activos. La cola sigue determinando cuál se expulsa.
Con 32.768 resultados retenidos, la mediana local de cinco tandas de
512 ciclos `start` y `wait` pasó de 51 a 19 µs por trabajo en OTP 29.
Las reducciones del proceso gestor pasaron de 2.361 a 316 por trabajo.
Con el límite por defecto de 256, las medianas fueron 20 y 19 µs.

Pasaron 51 pruebas offline de Jobs. Con tres trabajos activos y límite
de un resultado se comprobó el orden de expulsión al mezclar finalización
y cancelación. Sonda y mediciones en
`/tmp/exagent-jobs-retention.VjA4tV`.

**2026-11-22 — resultados de Jobs que terminan fuera de plazo.**
Con el vigilante demorado, un trabajo de 250 ms devolvió su valor a los
310 ms como `:succeeded`. La regresión reprodujo también el fallo con un
callback que devolvía el objeto a tiempo y un codificador que terminó
tarde. Tras revisión independiente, el trabajador comprueba su plazo
después de preparar el resultado y comunica `:timeout`.

Pasaron las 50 pruebas offline de Jobs. Se verificó el descarte del valor
tardío y la conservación de un resultado enviado a tiempo que el gestor
procesó después del vencimiento. El plazo puede interrumpir el envío en
el límite y los efectos ya ejecutados permanecen.

**2026-11-22 — prioridad de archivos al precargar memoria.**
Con un archivo de 80 kB y 160 bytes de presupuesto, el listado incluía
la ruta de una nota breve pero su contenido quedaba fuera del primer
mensaje al modelo. Tras revisión independiente, `Memory.preload/3`
acepta una lista ordenada en `:priority_paths`. La sonda ejecutó el
ejemplo de la guía y comprobó en el modelo de prueba que la preferencia
aparecía al priorizarla. Ambas variantes completaron una petición.

Pasaron 49 pruebas de memoria y ExDoc estricto. Se verificó el orden,
el corte por tamaño tras escapar, las rutas normalizadas y el rechazo
antes de leer el backend. Se excluyeron las tres pruebas de PostgreSQL.

**2026-11-22 — guardar una edición de memoria revisada por el host.**
Una sonda ETS reprodujo la pérdida de una nota al guardar un formulario
basado en una lectura anterior. Tras revisión se documentó cómo comparar
la huella del árbol revisado dentro de `Memory.update/3`. La comparación
de contenido permite guardar tras una reescritura idéntica y funciona con
los callbacks actuales de los backends. En una carrera forzada, otra
escritura se confirmó después de calcular la huella. El callback volvió
a leer las notas y rechazó el borrador con `{:error, :stale}`.

Pasaron las 22 pruebas de documentación, incluida la ejecución de los dos
bloques de la guía con creación, conflicto y recreación del archivo. En
la suite de memoria pasaron 47 pruebas offline y se excluyeron las tres
de PostgreSQL.

**2026-11-22 — localizar una pausa aunque falle la puntuación.**
La salida abrupta de un evaluador descartaba también la nota que guardaba
el ID de la continuación. Tras revisión independiente, la fila pausada de
Eval conserva el ID lógico antes de iniciar la puntuación. En el ejemplo
ejecutado desde la guía, las tres repeticiones produjeron tres IDs distintos
y cada uno recuperó su aprobación pendiente en ETS. Pasaron las 140 pruebas
de Eval y continuación, incluidos el lote interrumpido, la pausa sin
evaluadores y los IDs inválidos.

**2026-11-22 — cobertura del contador de peticiones en Eval.**
Una sonda offline obtuvo el mismo subtotal cero al declarar cero peticiones
y al fallar sin devolver métricas. Tras revisión independiente,
`summary.request_coverage` permite distinguir ambos casos y reconocer un
subtotal cuando solo algunos intentos aportan contador. Pasaron las 77
pruebas de Eval, incluida la regresión con suite vacía y con fallos que
conservan las peticiones admitidas. La cobertura se refiere a los resultados
que recibe Eval. La suite offline integrada de esta unidad pasó 2.916
pruebas y excluyó 33 (Postgres e integración), con semilla 60432.

**2026-11-22 — una decodificación del objeto exterior por snapshot.**
Tras la revisión independiente, ETS y Postgres reutilizan el mapa JSON al
comprobar el tipo de registro y cargar el snapshot. En OTP 29, con un
historial de agente de 656 kB, la mediana local de tres tandas pasó de
3,4 a 2,2 ms en lectura ETS y de 5,4 a 4,4 ms en escritura. Para una
sesión de 623 kB pasó de 3,8 a 2,9 ms en lectura y de 5,6 a 4,9 ms en
escritura. El paquete instalado en OTP 28 mostró la misma dirección.

La comparación conservó resultados y motivos de error en 124 casos con
bytes o filas del backend y 40 casos con mapas de continuación por versión
de OTP. Los bytes guardados de agente v4 y sesión v1 coincidieron con los
anteriores. Pasaron 146 pruebas offline, con 7 exclusiones. Las mediciones
son de ETS local. Evidencia en `/var/tmp/exagent-snapshot-envelope.CaJJmE`.

**2026-11-22 — conservar el último checkpoint legible.** ETS llegó a
confirmar una revisión de sesión con versión de política cero. El reinicio
fallaba después de perder la revisión previa. Los dos Stores incluidos
comprueban con el lector los bytes que van a escribir. La sesión también
valida la versión del códec antes de llamar a un Store personalizado.

Pasaron 109 pruebas focales offline, con 7 exclusiones. En ETS, con y sin
namespace, los rechazos conservaron la revisión previa. Tras corregir la
política, el checkpoint confirmó la revisión pendiente sin repetir el cambio.
El adaptador Postgres rechazó la entrada antes de enviar SQL al Repo de prueba.
El paquete instalado en OTP 28 y el checkout en OTP 29 coincidieron en las
sondas. Las dos versiones del paquete leyeron los mismos bytes válidos de
agente v4 y sesión v1. En OTP 28, para 656 kB de historial, la mediana de
escritura ETS pasó de 2,4 a 5,5 ms y con namespace de 5,4 a 8,7 ms.
Evidencia en `/var/tmp/exagent-snapshot-write.LXBAvr`.

**2026-11-22 — lectura de historiales en continuaciones de agente.**
La segunda validación del snapshot volvía a decodificar un historial ya
validado. Tras revisión independiente se reutilizan sus bytes, conservando
la validación de los metadatos normalizados. En OTP 29, con un registro ETS
de 659 kB y 300 mensajes, las medianas locales de `Continuation.get/2`
pasaron de 16,8–17,0 ms a 10,3–11,0 ms. La lectura de un agente pausado
de 308 kB pasó de 5,4 ms a 4,6 ms. El registro mantuvo sus bytes y la
aprobación posterior ejecutó una sola herramienta.

En 300 combinaciones coincidieron los valores y motivos de error con la
versión previa, incluidas las fechas fuera de rango tras normalizar a UTC.
Pasaron 155 pruebas focales offline. Evidencia en
`/var/tmp/exagent-snapshot-reads.ddJ1Dj`.

**2026-11-22 — política de uso inválida en pasos y delegados.** Un límite
negativo en B derribaba el Writer y el proceso llamante después del efecto
de A. La admisión de la secuencia y del router devuelve ahora el error del
campo antes de abrir el registro o ejecutar el selector. Un cero válido en
la cuota de peticiones sigue deteniendo solo el paso que necesita pedir al
modelo. Tras revisión independiente, los cargadores validan los delegados
al resolverlos y el Writer protege también la incorporación directa.

Se comprobaron las políticas de tipo incorrecto, `false` y las formas con
campos añadidos, ausentes o sustituidos. Dos rechazos directos conservaron
el Writer y la revisión y permitieron ejecutar el paso corregido. Un delegado
inválido tras aprobar el run dejó el registro reclamado en la revisión 51,
sin efectos nuevos. Un registro producido por la versión anterior en la
revisión 17 se recuperó en la 18 y completó B sin repetir A. Pasaron
201 pruebas focales offline, ExDoc y la verificación de enlaces. Las
sondas de admisión, incorporación y recuperación coincidieron en OTP 29
y en el paquete instalado sobre OTP 28. Evidencia en
`/var/tmp/exagent-step-usage.HLdeV6`.

**2026-11-22 — evaluar la respuesta final con el recibo de un paso.**
En una secuencia y un router, el juez rechazaba la respuesta al recibir
el historial vacío de la raíz. Tras revisión independiente, cada
`Eval.judge/1` puede elegir el historial de un paso directo con `:step`.
La sonda obtuvo la misma puntuación que al suministrar ese historial a
mano, tanto en fresco como al releer el registro, con un solo efecto por
workflow. El revisor HTTP local recibió el recibo elegido y la respuesta
global. Un ID ausente o duplicado produjo cero POST.

Pasaron las 129 pruebas focales de Eval, validadores y Flow. La evidencia
está en `/var/tmp/exagent-eval-judge-step.ypxseH`. La suite integrada de
la iteración anterior, incluida la validación de retención por paso,
pasó 2.907 pruebas con 33 exclusiones offline en
`.exagent-local/checks/20261122T091103Z-503819`.

**2026-11-22 — límites de retención antes de ejecutar un workflow.**
Con un límite inválido en B, una secuencia ejecutaba dos peticiones y
una herramienta en A y quedaba reclamada en la revisión 17. Un router
podía completar la rama A con la configuración inválida de B. Tras
revisión independiente, la admisión común de Composition y Flow comprueba
ambos límites efectivos en todos los pasos directos, también en resume.
Los límites de tamaño sobre datos reales siguen aplicándose en cada paso.

Con ReqLLM sobre HTTP local, la petición de A pasó de un POST a cero.
Corregido el límite, el mismo ID completó los dos pasos con dos POST.
Las regresiones cubren el valor del agente, la sustitución por opción,
el rechazo de `nil` explícito y la conservación de la revisión aprobada.
Evidencia en `/var/tmp/exagent-step-retention.WzZiEE`.

**2026-11-22 — diagnóstico de fallo del selector o la mezcla de Flow.**
Cinco fallos de host con cero llamadas a herramientas se atribuían a un
lote de herramientas. Tras revisión independiente, el parcial identifica
la fase confirmada y los mapas portables nuevos describen la causa. La
lectura de seis registros anteriores conservó sus bytes y obtuvo la fase
del frame. El paquete anterior pudo leer los seis registros nuevos.

Con ReqLLM sobre HTTP local, el selector inválido hizo cero POST y el
fallo de mezcla hizo uno. La lectura terminal conservó ambos contadores.
Al perder el acuse de la escritura terminal, la fase solo apareció tras
confirmar el registro. Las sondas coincidieron en OTP 29 y en el TAR con
OTP 28. Pasaron 62 pruebas offline de Flow, ExDoc y sus enlaces.
Evidencia en `/var/tmp/exagent-flow-errors.ApyLMo`.

**2026-11-22 — uso de herramientas por paso en Eval.** Una secuencia y
un Flow paralelo ejecutaron dos llamadas con el mismo nombre e ID en
pasos distintos. El criterio sobre el historial vacío de la raíz contó
cero. Tras revisión independiente, `Eval.tool_called/2` admite `step:`
para aplicar sus filtros al historial retenido de un paso concreto.
En un router, la rama seleccionada registró una llamada y la rama sin
iniciar registró cero. Durante una pausa de aprobación se observó una
escritura solicitada y cero completadas. Tras aprobarla se observó una
completada y la lectura terminal conservó el mismo recibo.

Las seis ejecuciones de secuencia, paralelo y router coincidieron con
la selección manual. Pasaron diez controles de atribución, historiales
ambiguos y omisiones. La sonda, la pausa y el ejemplo de la guía
coincidieron en OTP 29 y en el TAR con OTP 28. Pasaron 136 pruebas
focales, ExDoc y sus enlaces. Con el ajuste final del diagnóstico de la
raíz pasaron las 76 pruebas de Eval y del router afectado. Evidencia en
`/var/tmp/exagent-eval-step-calls.Wx1YKN`.

**2026-11-22 — precio conocido con tokens parciales al completar un workflow.**
Una secuencia y un Flow perdían el total de cuatro céntimos porque una
de sus dos peticiones omitió los tokens de salida. Tras revisión
independiente, el resultado y Eval conservan el precio y la cobertura
completa de entrada que figuran en el registro confirmado. Con ReqLLM
sobre HTTP local, un segundo precio de cero dio un total conocido de dos
céntimos. Un segundo precio ausente dejó dos céntimos de subtotal. Un
503 seguido de éxito en Fallback mantuvo el coste desconocido.

En OTP 29 y en el TAR con OTP 28 coincidieron ocho escenarios HTTP y
24 combinaciones de secuencia o Flow, precios, tokens y evaluadores.
Las mismas 24 combinaciones se leyeron desde registros anteriores con
igual resultado y sin cambiar sus bytes. Se conservaron los controles
de contabilidad rechazada, pausa e incertidumbre. Pasaron 215 pruebas
focales offline, ExDoc y sus enlaces. Evidencia en
`/var/tmp/exagent-structural-price.j1fumZ`.

**2026-11-22 — estado de un workflow terminado en Eval.** Al evaluar una
secuencia o un Flow con dos peticiones, el informe perdía el estado
`:completed` que había devuelto el target. Tras revisión independiente, la
fila conserva ese estado. Lo verificaron 16 casos con ETS, con y sin
evaluadores, en OTP 29 y en el TAR instalado sobre OTP 28. La reanudación
de un router ya terminado produjo una fila con la salida original y las
dos peticiones, en la misma revisión. Pasaron 133 pruebas focales, ExDoc
y sus enlaces. Evidencia en `/var/tmp/exagent-eval-workflow.1s5Zvt`.

Esta unidad detectó una diferencia de contabilidad anterior a Eval. En una
secuencia con dos precios de prueba de dos céntimos y un informe de tokens
parcial, el registro confirmado conserva cuatro céntimos disponibles. El
resultado público de la secuencia solo comunicaba el subtotal. La sonda
`ledger-cost.log` distingue el registro, la proyección y la fila de Eval.

**2026-11-22 — memoria al terminar las ramas de Flow.** Tras revisión
independiente, las ramas envían una confirmación de éxito de tamaño fijo.
Con cuatro modelos de 100.000 pares de enteros cada uno, sus respuestas
y avisos de terminación pendientes pasaron de añadir 16.016.672 bytes
al proceso coordinador a añadir 864 con un buzón `:off_heap`. El flujo
entregó las cuatro salidas en orden y registró cuatro peticiones. Las
mediciones coincidieron en OTP 29 y en el TAR con OTP 28. Con el buzón
predeterminado de OTP 28 se pasó de 16.016.384 a 416 bytes en el mismo
caso. Pasaron 62 pruebas offline de Flow y la verificación de ExDoc y
sus enlaces. Evidencia en `/var/tmp/exagent-flow-reply.pRAOjA`.
La verificación integrada hasta esta mejora pasó 2.901 pruebas con 33
exclusiones en nueve particiones. También pasaron el harness, ExDoc, los
enlaces, la igualdad del TAR y el aislamiento del paquete. Recibos en
`.exagent-local/checks/20261122T083638Z-357191`.

**2026-11-22 — mensajes del llamante durante un Flow.** Un flujo paralelo
nuevo y un router reanudado consumían el resultado de un trabajo ajeno
y dejaban su aviso de terminación en el buzón. Cada rama identifica ahora
su intento mediante el PID del Writer. En ambos casos el llamante recibió
sus tres mensajes en el orden original, y las ramas completaron con los
mismos resultados y el mismo número de peticiones. La prueba de regresión
falló con el código anterior. Pasaron 62 pruebas offline de Flow, ExDoc
y sus enlaces. La sonda coincidió en OTP 29 y en el TAR local con OTP 28.
Evidencia en `/var/tmp/exagent-flow-mailbox.pFtjee`.

**2026-11-22 — un Flow en el ejecutor de secuencias.** La llamada errónea
hacía nueve llamadas al backend de Store y dejaba el ID reclamado en la
revisión 2, con cero peticiones al modelo. Tras revisión independiente,
las cláusulas de entrada de `Composition.run/3` y `resume/3` rechazan el tipo
antes de acceder al Store. La llamada correcta a `Flow.run/3` completó
inmediatamente con el mismo ID. También se recuperó un registro creado
antes del cambio tras expirar su lease y se reanudó con el router original.
Los resultados y el número de accesos coincidieron en OTP 29 y en el TAR
con OTP 28. Pasaron 136 pruebas de Flow, secuencia y Writer, y ExDoc con
sus enlaces. Evidencia en `/var/tmp/exagent-coordination-entry.ChM1eS`.

**2026-11-22 — intentos afectados por un error de evaluación.** La
cabecera de CI mostraba cero errores cuando fallaba un evaluador. Tras la
revisión independiente, `summary.grading_error_runs` cuenta cada intento
afectado una vez. En cinco intentos con un plazo vencido, una excepción
de evaluación y un fallo del target, la cabecera distingue un fallo del
target y dos intentos con errores de evaluación. Se conservaron las demás
métricas y las filas en 384 combinaciones. Los escenarios con revisores
ReqLLM sobre HTTP local y los controles de timeout coincidieron en OTP 29
y en el TAR con OTP 28. Pasaron 114 pruebas focales y ExDoc con sus enlaces.
Evidencia en `/var/tmp/exagent-eval-grading-runs.r7yZhV`.

**2026-11-22 — cobertura de entrada y salida en Eval.** Un agente con
delegación y un POST local a ReqLLM comunicó 11 tokens de entrada completos
y dos de salida parciales. Eval marcaba las dos cifras como parciales.
Tras revisión independiente, el informe conserva la dirección completa.
El control con una respuesta sin uso siguió marcando como parcial el
conteo de las peticiones restantes, tanto en streaming como en modo normal.
Pasaron 154 pruebas focales y ExDoc con sus enlaces. De 5.400 combinaciones
comparadas, cambiaron diez etiquetas en ejecuciones satisfactorias con
cobertura asimétrica. Las comparaciones y las seis ejecuciones con HTTP
local coincidieron en OTP 29 y en el TAR con OTP 28.
Evidencia en `/var/tmp/exagent-eval-directions.ot2bqw`.
La verificación integrada pasó 2.900 pruebas, con 33 exclusiones. ExDoc,
los enlaces, la igualdad del TAR y el aislamiento del paquete pasaron en
`.exagent-local/checks/20261122T080606Z-229143`.

**2026-11-22 — campos desconocidos en la tarifa plana.** Con ReqLLM y HTTP
local, una errata en la tarifa de salida permitió un efecto y dos POST
bajo un tope de nueve céntimos. Tras revisión independiente, el constructor
rechazó la errata y las claves de texto antes del primer POST. Con las dos
tarifas correctas se detuvo a diez céntimos. Omitir la salida a propósito
siguió permitiendo la operación con ocho céntimos parciales. Pasaron 202
pruebas focales y ExDoc con sus enlaces. Las cinco filas HTTP coincidieron
en el checkout con OTP 29 y en el TAR con OTP 28. Se conservaron las 441
combinaciones de claves admitidas, valores y contadores de la sonda.
Evidencia en `/var/tmp/exagent-price-options.Awx6XZ`.

**2026-11-22 — coste de un stream que actualiza una sola dirección.** Con
un informe inicial de 8/2 tokens y un cierre que elevaba la salida a 40,
el presupuesto estimado de veinte céntimos permitía ejecutar la herramienta.
Tras revisión independiente, el subtotal sube de 10 a 48 y la herramienta
queda sin ejecutar. El modo estricto conserva el rechazo por coste
desconocido. Pasaron 224 pruebas focales y ExDoc con sus enlaces. En OTP 29
y en el TAR con OTP 28 coincidieron los cuatro casos de ejecución y las
diez secuencias de actualizaciones, incluida la restauración del scope sin
volver a tasarlo. Un recibo antiguo mantuvo su replay. Evidencia en
`/var/tmp/exagent-token-sums.IcQC2Q`.

Antes de este cambio, la verificación integrada de la contabilidad y las
guías pasó 2.897 pruebas con 33 exclusiones, ExDoc, TAR y aislamiento en
`.exagent-local/checks/20261122T075043Z-158381`.

**2026-11-22 — alcance de los subtotales antiguos dentro de un run.**
Las guías explican la diferencia entre dos filas de Eval (8 tokens de
entrada parciales) y dos respuestas dentro de la misma fila (408 parciales).
Se aplazó modificar la suma tras reproducir el rechazo de una continuación
válida con el cambio directo. Con límite estimado de 50, el run actual
se detuvo tras dos peticiones y un efecto. Con límite de ocho se detuvo
tras la primera petición, antes del efecto. Las decisiones coincidieron en
OTP 29 y en el consumidor local con OTP 28. El consumidor pudo además
repetir un recibo de reconciliación escrito en OTP 29 con el contador
antiguo de 400. Evidencia en `/var/tmp/exagent-token-sums.IcQC2Q`.

**2026-11-22 — tokens disponibles en un informe de Eval.** Una respuesta
actual con 8/2 tokens y un historial antiguo con 400/90 de cobertura
desconocida producían un subtotal de 408/92. Tras revisión independiente,
el resumen y la consola indican 8/2 parciales. La fila antigua conserva
sus cifras y el coste conocido sigue en nueve céntimos. Pasaron 146 pruebas
focales y ExDoc con sus enlaces. Coincidieron el ensayo HTTP con un caso
fallido y las 2.401 combinaciones de filas en OTP 29 y en el TAR con OTP 28.
Queda pendiente la suma dentro de una sola ejecución. Al combinar allí las
dos respuestas, `Usage.sum/1` ya entrega 408/92 con cobertura parcial antes
de llegar a Eval. La sonda conserva esa reproducción por separado.
Evidencia en `/var/tmp/exagent-eval-price-report.M4jokx`.

**2026-11-22 — cobertura al recalcular el coste de un historial.** Tras
un 503 y un respaldo con ocho tokens de entrada y dos de salida, recalcular
el precio sobre el uso restaurado de JSON convertía nueve céntimos parciales
en un total. Con un tope estricto de diez, el host enviaba otro POST.
Tras revisión independiente, obtiene `{:partial, 9.0}` y detiene esa
petición. El tope estimado de diez la permite y el de nueve la detiene.
Las 400 combinaciones de tarifas y contadores sin marcas parciales conservaron
sus resultados. La sonda de 27 cotizaciones y los cuatro casos de HTTP
local coincidieron en OTP 29 y en el paquete local con OTP 28. Pasaron 173
pruebas focales y ExDoc con sus enlaces.
Evidencia en `/var/tmp/exagent-quote-coverage.lfx459`.

**2026-11-22 — cotización en el chequeo directo de presupuesto.** El host
rechazaba ocho céntimos parciales con tope estimado de nueve. Tras revisión
independiente, se admite el siguiente POST local bajo ese tope y se detiene
al llegar a ocho. Las dieciséis decisiones de la sonda, incluidos sus motivos,
coincidieron con ExecutionScope. Otras 288 combinaciones con números o
`nil` conservaron los resultados anteriores. Pasaron 90 pruebas focales y
ExDoc con sus enlaces. La sonda de HTTP y ambas comparaciones coincidieron
en OTP 29 y en el paquete local con OTP 28.
Evidencia en `/var/tmp/exagent-limit-quote.zqqzg2`.

El gate integrado previo, hasta la tarifa parcial, pasó 2.894 pruebas con
33 exclusiones, ExDoc y la comprobación del TAR en
`.exagent-local/checks/20261122T072313Z-40984`.

**2026-11-22 — tarifa parcial en presupuestos de ejecución.** Con ocho
tokens de entrada a un céntimo cada uno y dos de salida sin tarifa, un
tope estimado de siete permitía ejecutar una herramienta. Tras revisión
independiente, el run se detiene con ocho céntimos de subtotal, un POST y
cero efectos. Con tope de nueve y aprobación en ETS, completa con dos POST
y un efecto. El subtotal sobrevive a la reanudación y el total sigue
desconocido. Dos delegados con ocho céntimos parciales y tres completos
suman once parciales para el padre. Al restaurar dos registros de uso
exportados por el tag `v2.3.0` se conservaron los datos y las decisiones de
admisión. Pasaron 259 pruebas focales y ExDoc con sus enlaces. Las sondas
de contabilidad, HTTP local, delegación y restauración coincidieron en
OTP 29 y en el paquete local con OTP 28.
Evidencia en `/var/tmp/exagent-cost-rates.tRUYSr`.

**2026-11-22 — selección de modelos y opciones de reintento duplicadas.**
Con el límite de una petición, invertir dos entradas `max_retries` cambió
el tráfico de cuatro POST a dos. Tras revisión independiente, ambas listas
y una configuración con dos entradas `models` se rechazaron al construir
el modelo, antes del primer POST. Al aplicar `Keyword.merge/2` se observó
un POST al primario y otro al respaldo. Los seis campos se comprobaron en
ambos órdenes. Coincidieron los resultados en OTP 29 y desde el paquete
local en OTP 28. Pasaron 93 pruebas focales y ExDoc con sus enlaces.
Sonda en `/var/tmp/exagent-fallback-options.fW1IF4`.

**2026-11-22 — tiempo del observador durante el backoff.** Fallback esperaba
otros 240 ms después de un manejador que ya había tardado 260 ms. Perdía así
un reintento válido con un plazo de 410 ms. Tras la revisión independiente,
las dos rutas de petición retomaron ese intento a los 261 ms. Con ReqLLM y
HTTP local, el segundo POST respetó `Retry-After: 1` y llegó a los 1.106 ms.
Cuando el manejador agotó el plazo hubo un solo POST. Los diez casos de la
sonda y los tres escenarios HTTP dieron los mismos resultados en OTP 29 y
en el paquete local con OTP 28. Pasaron 106 pruebas focales y ExDoc con sus
enlaces. Sonda en `/var/tmp/exagent-retry-wait.x11aAS`.

La verificación integrada inmediatamente anterior, hasta la cobertura del
error de Fallback, pasó 2.890 pruebas con 33 exclusiones, ExDoc y los
controles del TAR en `.exagent-local/checks/20261122T070055Z-4138038`.

**2026-11-22 — cobertura de los intentos en una respuesta de error.**
Tras revisión independiente, Fallback conserva el subtotal de un error con
respuesta parcial y deja el total desconocido si un intento anterior carece
de informe. Con ReqLLM y HTTP local, un 503 seguido de una respuesta truncada
dejó tres tokens de entrada y dos de salida con cobertura parcial. El mismo
respaldo por sí solo conservó la cobertura completa de su informe. Las doce
combinaciones de modo, selección y anidamiento coincidieron en OTP 29 y en
el paquete local con OTP 28. Un estimador que exige cobertura completa recibió
la distinción y pudo devolver `:unknown`. Pasaron 120 pruebas focales y ExDoc
con sus enlaces. Sonda en `/var/tmp/exagent-fallback-error-usage.9Hhdd6`.

**2026-11-22 — estado de adaptador al reintentar un modelo.** Tras un 503,
Fallback adoptaba el cursor devuelto por el adaptador y repetía la petición
sin comprobar si ese cursor aceptaba el historial. Tras revisión independiente,
el ensayo con ReqLLM y HTTP local mostró el segundo POST al candidato
actualizado cuando era compatible, al respaldo si había incompatibilidad
y ningún segundo POST ante un rechazo terminal. Sin respaldo o al agotarse
el plazo durante la comprobación, se conservó el 503 original y su demora.
Los 16 escenarios con y sin streaming coincidieron en OTP 29 y desde el TAR
local en OTP 28. Pasaron 78 pruebas focales y ExDoc con sus enlaces.
Sonda en `/var/tmp/exagent-fallback-policy.ewyEyy`.

**2026-11-22 — umbral y filtro de RepeatGuard.** Con ReqLLM sobre HTTP
local, invertir dos umbrales produjo tres o cinco peticiones y dos o
cuatro ejecuciones de herramienta. Tras revisión independiente, el
constructor rechaza el umbral o el filtro duplicado antes de la primera
petición. Al combinar las opciones con `Keyword.merge/2`, el aviso llegó
tras la segunda ejecución. En otro run con ETS y dos aprobaciones, se
reconstruyó el agente en cada reanudación y se observó un solo aviso en
la última petición, con el registro completado. Coincidieron OTP 29 y el
paquete local en OTP 28. Pasaron 104 pruebas focales y ExDoc con sus
enlaces. Sonda en `/var/tmp/exagent-repeat-notes.5gVmeT`.

**2026-11-22 — copias de JSON dentro del límite de salida.** Al devolver
un mapa intacto, el proceso del hook conservaba hasta la siguiente
recolección un binario adicional de 30.011 o 448.011 bytes en las dos
muestras medidas. Tras la revisión independiente, mide la iodata y en esas
muestras ya no se observa esa copia. Los contenidos, los bytes declarados
y las llamadas a `on_truncate` coincidieron con la versión anterior en
2.187 comparaciones en OTP 29 y desde el TAR local en OTP 28. Un encoder
de fragmentos se invocó una sola vez en cada caso, tanto al conservar como
al recortar. Pasaron 95 pruebas focales en OTP 29, 13 del paquete en OTP 28
y ExDoc con sus enlaces. El coste adicional al recortar se detalla en
el diseño. Sonda en `/var/tmp/exagent-outlimit-iodata.DB7XlK`.

**2026-11-22 — sugerencias al buscar sin aciertos.** Un catálogo de 201
herramientas presentaba sus primeros 200 nombres con el mismo rótulo que
uno completo. Tras revisión independiente, el mensaje indica cuándo la
lista es parcial. En un agente local se guardó ese resultado y, al
restaurar el historial JSON, el modelo localizó por nombre la herramienta
201 y la ejecutó una vez. Con 984 herramientas, la mediana del callback
para una consulta vacía bajó de 73 a 15 µs. Pasaron 33 pruebas focales.
Las 9.243 comparaciones con la versión anterior en los dos catálogos de
menos de 200 herramientas coincidieron en OTP 29 y en el TAR local bajo
OTP 28. Sonda en `/var/tmp/exagent-tool-search-miss.vO2pQx`.

**2026-11-22 — búsqueda de varios nombres exactos.** Con las primeras 40
herramientas de un catálogo de 984 pedidas en orden inverso y un límite
de cinco, el buscador pasó de examinar 984 entradas a cinco. Para el
último nombre siguió examinando 984. Tras revisión independiente, la
mediana del callback con los 40 primeros nombres pasó de 65 a 22–23 µs
en OTP 29. En cada una de las dos versiones de OTP (29 y 28), las 9.243
comparaciones con la implementación anterior dieron el mismo resultado
completo, incluidos tres formatos del índice y tres límites. Un agente
local reconstruyó la misma oferta tras restaurar el historial JSON.
Pasaron 28 pruebas focales y ExDoc con sus enlaces. Evidencia en
`/var/tmp/exagent-tool-search.cFjLGq`.

**2026-11-22 — casos de Eval antes de la primera petición.** Un nombre de
tipo tupla permitía ejecutar toda la suite y fallaba al formatear un caso
rechazado. Un target de función podía recibir opciones con claves de texto.
Tras revisión independiente, Eval comprueba nombre, metadatos y forma de
las opciones de cada caso antes de iniciar los intentos. Con ReqLLM y HTTP
local, cada una de las tres suites inválidas pasó de cuatro POST a cero.
El control válido mantuvo sus cuatro POST. Una función recibió su entrada
de tipo tupla y sus dos opciones con la misma clave. Los resultados
coincidieron en OTP 29 y desde el TAR local en OTP 28. Pasaron 111 pruebas
focales y ExDoc con sus enlaces. Sonda en
`/var/tmp/exagent-eval-case-shape.f4Qk5Y`.

**2026-11-22 — comparación Unicode en los evaluadores de texto.** Dos
criterios anunciaban una regresión al cambiar «Straße» por «STRASSE» en
la respuesta. Tras la revisión independiente, ambos aplican el plegado de
mayúsculas de OTP a los operandos UTF-8. En 297 casos de Unicode 16 con
un modelo de prueba, los aciertos conjuntos pasaron de 172 a 297 con las
mismas 297 peticiones. Se verificaron también la sigma final, una nota
parcial, las coincidencias sensibles y el tratamiento anterior de bytes
inválidos. Coincidieron OTP 29 y el TAR local instalado en OTP 28.
Pasaron 110 pruebas focales y ExDoc con sus enlaces. En una cadena densa
de 67.500 bytes, el plegado con validación tomó 2,9 ms frente a 0,95 ms
al convertir a minúsculas. Sonda en `/var/tmp/exagent-eval-cases.gyVEzo`.

**2026-11-22 — omisiones visibles en la transcripción de revisión.** Una
respuesta omitida por retención y un historial vacío llegaban como el mismo
texto a `Eval.judge/1`. Tras revisión independiente, la transcripción señala
el turno con partes omitidas. Se comprobó el prompt con el JSON exportado
por el runtime, las partes visibles en un historial mixto, la omisión solo
de uso y el aviso que queda fuera del presupuesto. Pasaron 141 pruebas
focales. Evidencia en `/var/tmp/exagent-transcript-omission.xB0Upt`.

**2026-11-22 — evidencia incompleta en el recuento de herramientas.** Una
respuesta con una llamada demasiado grande recibió una marca de omisión.
Al reimportar su JSON, `Eval.tool_called/2` certificaba cero solicitudes.
Tras revisión independiente, las llamadas visibles permiten demostrar
presencia o exceso, y los recuentos indeterminados dan error de calificación.
Con dos solicitudes visibles y una respuesta omitida, el filtro del pedido
9 pasó y el recuento exacto de dos quedó indeterminado. La omisión limitada
al uso o al contenido del retorno conservó las notas. Los 20 resultados
coincidieron en OTP 29 y al leer la respuesta exportada desde el TAR local
en OTP 28. Pasaron 106 pruebas focales con avisos tratados como errores
y ExDoc con sus enlaces. Sonda en `/var/tmp/exagent-eval-call-args.KlgwuI`.

**2026-11-22 — repetir evaluaciones con aprobación.** Con tres intentos y
una clave compartida, solo uno llegó a la pausa. Los otros dos encontraron
el registro pendiente en serie o un conflicto de escritura en paralelo.
Tras revisión independiente, la guía muestra cómo asignar una clave por
intento y localizar su aprobación desde el informe. Se ejecutó el bloque
publicado con ETS en OTP 29 y desde el TAR local en OTP 28 con PostgreSQL
17.4. Tras reiniciar la base y la VM, se aprobaron y reanudaron los tres
intentos a partir de las claves conservadas. Se observaron tres efectos y
cero repeticiones de la petición inicial. Pasaron 127 pruebas focales y
ExDoc con sus enlaces. Sonda en `/var/tmp/exagent-eval-repeat.JCtTC1`.

**2026-11-22 — configuración de evaluadores antes de la primera petición.**
Un struct con umbral `-1` hacía que tres calificaciones negativas aprobasen
y que `Report.compare/2` anunciase una mejora de 0 a 1. Tras la revisión
independiente, el constructor y la suite usan el mismo criterio de validez.
Los cinco casos de umbral, nombre o aridad inválidos se rechazaron con cero
peticiones y cero calificaciones. Con ReqLLM contra HTTP local, el umbral
negativo pasó de tres POST a cero. Los umbrales válidos 0 y 1 produjeron
tres POST cada uno y conservaron sus calificaciones. Se verificó en OTP 29
y desde el TAR local en OTP 28. Pasaron 107 pruebas focales y ExDoc con sus
enlaces. Sonda en `/var/tmp/exagent-eval-compare.3ztn1R`.

**2026-11-22 — opciones efectivas de cada caso de Eval.** Tras revisión
independiente, una clave desconocida, una duplicada o un historial inválido
en el segundo caso de un agente dieron un error con el nombre del caso antes
de ejecutar el primero. Antes, con dos repeticiones, la suite producía un
50 % de aprobados, dos errores y dos peticiones. Con ReqLLM y un servidor
HTTP local se pasó de dos POST a cero para la suite inválida y se
conservaron los cuatro de la válida. Se comprobaron también el historial
sobrescrito por el caso, las opciones propias de una función objetivo y el
plazo vencido por intento, en OTP 29 y desde el TAR local en OTP 28.
Pasaron 150 pruebas focales y ExDoc con sus enlaces. Evidencia en
`/var/tmp/exagent-eval-run-opts.qebX2C`.

**2026-11-22 — opciones del agente en segundo plano antes del alta.**
Tras revisión independiente, Jobs usa la validación estructural de
`ExAgent.run/3`. Con una clave desconocida, una duplicada o un historial
inválido, el padre pasó de recibir `"running"` y dejar un trabajo fallido
a recibir `"not_started"` sin ID. No hubo trabajos ni peticiones del hijo.
Las opciones válidas dieron una petición y un resultado. Un callback del
host que registró un efecto antes de lanzar `ArgumentError` o salir dejó
la continuación incierta. Los siete casos se comprobaron en ETS con OTP 29
y con el TAR local en OTP 28. Tras reiniciar PostgreSQL 17.4 y la VM se
leyeron del historial los cinco avisos y se comprobaron los dos registros
inciertos. Pasaron 156 pruebas focales, el control adicional de excepción
del callback y ExDoc con sus enlaces. Sonda en
`/var/tmp/exagent-job-run-options.vHZfBN`.

**2026-11-22 — validación del callback en herramientas de segundo plano.**
Una herramienta con `takes_ctx: :inherit` ejecutaba un efecto al pasar por
`Jobs.background/2`, aunque el run directo la rechazaba antes de pedir una
respuesta al modelo. Otras tres firmas inválidas dejaban trabajos fallidos
en el almacén. Tras la revisión independiente, las cuatro se rechazaron al
construir el wrapper, con cero trabajos y cero efectos. Las dos firmas válidas
completaron una vez en OTP 29 y desde el TAR local en OTP 28. Pasaron 118
pruebas focales, formato y ExDoc con sus enlaces. Evidencia en
`/var/tmp/exagent-integrated-session-jobs.uF4x7t`.

**2026-11-22 — verificación integrada de Session, eventos y Jobs.**
La instantánea incluye los cambios hasta el tratamiento de errores del
codificador de Jobs, anterior a la validación del callback descrita arriba.
Pasaron 2.876 pruebas offline con 33 exclusiones en nueve particiones
en 241 s. El TAR coincidió byte por byte con el de las fuentes probadas.
El harness, ExDoc, los enlaces y el aislamiento del paquete también pasaron.
Recibos en `.exagent-local/checks/20261122T054509Z-3809154`.

**2026-11-22 — resultado de un trabajo cuando su codificador lanza o sale.**
Tras la revisión independiente, Jobs conserva el éxito del trabajo y entrega
el texto `inspect` acotado. En OTP 29 y desde el TAR local en OTP 28, cada
trabajo y cada codificador se ejecutaron una vez. El estado consultado por
la herramienta y el aviso recibido por el modelo coincidieron con
`Jobs.wait/3`. El Server tramitó un único turno por aviso con el ID original.
Un `throw` o `exit` dentro del trabajo siguió dando `:failed`. Pasaron 108
pruebas focales en OTP 29, ExDoc estricto y la comprobación de enlaces.
Sonda en `/var/tmp/exagent-jobs-encoder.3luyvu`.

**2026-11-22 — reintento de modelo tras reiniciar PostgreSQL y la VM.**
Se verificó el TAR local en OTP 28 con PostgreSQL 17.4 y un adaptador de
modelo de prueba. En la revisión 3, `Continuation.get/2` devolvió el
intento en ejecución y cero reintentos, incluso después de vencer el lease.
La recuperación ofreció un reintento en la revisión 4. Se reiniciaron de
nuevo la base y la VM tras autorizarlo en la revisión 5. Repetir la
autorización antes y después de reanudar devolvió el recibo existente.
El registro terminó en la revisión 9 con dos peticiones, los mismos mensajes
y clave en ambas, y un intento histórico incierto. Pasaron además las 13
pruebas de reintento y reconciliación de modelo en OTP 29. Sonda y registros
en `/var/tmp/exagent-retry-postgres.1tM1Nz`.

**2026-11-22 — correlación de eventos por miembro de Session.** Tras revisión
independiente, el sobre expone el mismo ID que el payload en altas, bajas,
cambios de estado compartido y cambios de turno. En ETS, filtrar el JSON
por los IDs `7`, `"7"` y `"guest"` pasó de cero coincidencias a 3, 1 y 3.
Con un acuse perdido, el actor saliente y el entrante conservaron la misma
revisión no confirmada. Desde un TAR local en OTP 28, tras reiniciar la VM y
PostgreSQL 17.4, completar una aprobación produjo un efecto y dos eventos
con IDs distintos en la revisión 6. Pasaron 139 pruebas focales en OTP 29
y ExDoc. Sonda en `/var/tmp/exagent-session-event-id.W9c0uu`.

**2026-11-22 — error de codificación del evento tras confirmar un turno.**
Tras revisión independiente, el Server devuelve el resultado original si
el encoder de la salida lanza un término o sale al preparar el evento.
En ETS, ambos fallos pasaron de una revisión confirmada sin acuse a un
evento JSON con el marcador de error, respuesta confirmada y segundo turno
en el mismo proceso. Se comprobó también el tratamiento de bytes sin UTF-8
y de campos opcionales en resultados parciales. Desde el TAR local en OTP 28,
un turno con PostgreSQL 17.4 produjo una sola escritura de herramienta. Tras
reiniciar la base y la VM se recuperaron las dos respuestas y el recibo.
Pasaron 190 pruebas focales en OTP 29 y ExDoc. Sonda en
`/var/tmp/exagent-terminal-event.mkMhrt`.

**2026-11-22 — contexto de las políticas de turno.** Se documentaron el
orden de entrada de `init/1`, la enumeración del roster y las consultas
repetidas a `can_act?/3`. En ETS se observó una consulta para el actor
saliente y dos para el entrante en un único turno confirmado; al restaurar,
el callback recibió el roster guardado con la nueva referencia del host.

Se aplazó la caché de participantes tras revisión independiente. Con 4.096
miembros redujo un avance round-robin sin Store de 120 a 10 µs, pero las
dos versiones tardaron unos 3 µs con cuatro miembros. Con 4.096 y un
checkpoint ETS por turno, las medianas en dos pasadas por variante fueron
3,13–3,18 ms frente a 2,79–2,87 ms. Los ejemplos del repositorio y el
consumidor local inspeccionado usan grupos pequeños. Retomar si un perfil
de aplicación muestra que compensa mantener la lista sincronizada al
incorporar, retirar, reenlazar y restaurar miembros. La variante permanece
en la sonda `/var/tmp/exagent-session-context.VY9HsI`.

**2026-11-22 — preparación del orden de iniciativa.** Tras revisión
independiente, la política usa un conjunto temporal para localizar los
miembros omitidos. Con 8.192 IDs en orden inverso, la mediana de un ciclo
local de arranque y parada pasó de 107,4 a 8,2 ms en OTP 29. Con cuatro
IDs se midieron 6,4 y 6,5 µs. En OTP 29 y en un consumidor del TAR local
con OTP 28, las 66.385 rotaciones comparadas coincidieron con la versión
anterior. En ambos se recuperó desde ETS el cursor de una sesión de 1.024
miembros. Pasaron 109 pruebas focales y ExDoc. Evidencia en
`/var/tmp/exagent-initiative-order.EwqqXo`.

**2026-11-22 — identidad exacta en las políticas de turno.** Tras revisión
independiente, las tres políticas distinguen las mismas claves que el roster.
En 240 secuencias de 81 operaciones se compararon dos sesiones idénticas
salvo por el tipo de sus IDs. Antes coincidían 82 secuencias completas; tras
el cambio coincidieron las 240 en respuesta, actor, miembros y estado. La
prueba de persistencia comprueba también el rechazo de un actor `10.0` con
miembro `10`. Pasaron 102 pruebas focales en OTP 29. Sonda en
`/var/tmp/exagent-session-identity.8eNYMJ`.

**2026-11-22 — reinicio de Session tras cambios de participantes.** Tras
revisión independiente, Session restaura el roster guardado y reanexa las
referencias del host para los miembros presentes. En ETS, las tres políticas
recuperaron el turno y dieron el siguiente al miembro recién incorporado.
Al matar el proceso, el supervisor que antes terminaba en `:shutdown`
arrancó un reemplazo con la misma revisión. Se comprobaron los rechazos por
tipo incompatible y por binding para un ID ausente en snapshots v2 y v3.
Desde el TAR local en OTP 28, tras reiniciar PostgreSQL 17.4 y la VM, una
sesión recuperó su equipo y su aprobación pendiente, completó un efecto y
avanzó al nuevo miembro. Pasaron 100 pruebas focales en OTP 29 y ExDoc.
Sonda en `/var/tmp/exagent-session-roster-restart.iS4Mm8`.

**2026-11-22 — diagnóstico del códec de estado compartido.** Tras revisión
independiente, Session incluye la conversión a JSON en el manejo de errores
de `encode/1`. En ETS se comprobó el diagnóstico fijo en el turno y al
reintentar el guardado. Con `throw` y `exit` desapareció el valor del
encoder de la salud y del evento. Desde el TAR en Elixir 1.18.4/OTP 28,
dos sesiones en PostgreSQL 17.4 recuperaron respectivamente la revisión 1
tras descartar el cambio en memoria y la 2 tras reintentar solo el
checkpoint. Se reiniciaron PostgreSQL y la VM. Pasaron 122 pruebas focales
en OTP 29 y la verificación de ExDoc. Sonda en
`/var/tmp/exagent-session-codec.ioOOGE`.

**2026-11-22 — metadatos recuperables en Server y Session.** Tras revisión
independiente, ambos validan la representación JSON antes de consultar el
Store. Con ETS, ocho arranques inválidos fallaron antes del turno y cuatro
válidos guardaron y recuperaron un checkpoint. Se comprobó el valor original
en eventos y una sola invocación del encoder del host también en el Server
con continuación. Pasaron 116 pruebas focales en OTP 29 y la comprobación
de ExDoc. Desde el TAR local en Elixir 1.18.4/OTP 28 se recuperaron los tres
tipos de checkpoint tras reiniciar PostgreSQL 17.4 y la VM del consumidor.
Sonda en `/var/tmp/exagent-runtime-metadata.VbsYQv`.

**2026-11-22 — roles recuperables de la política de turnos supervisada.**
Tras la revisión independiente, una Session nueva rechaza roles que su
códec no podría restaurar. En ETS, cinco configuraciones inválidas dejaron
libre el mismo ID, con el que luego se confirmó y restauró un turno válido.
Coincidieron 19.440 resultados de restauración con la versión anterior de
las tres políticas integradas. Pasaron 123 pruebas focales en OTP 29.
Sonda en `/var/tmp/exagent-supervisor-roster.4yNasQ`.

**2026-11-22 — ID de sesión accesible por PID.** Tras revisión independiente,
`Session.health/1` devuelve el ID que se usa en el tema y en los eventos.
El escenario de cambio de turno ya se suscribe usando la API pública y el
ejemplo de la guía recibió el primer evento con un ID generado. Se probó
con y sin namespace y con ID explícito. Pasaron 70 pruebas focales en OTP 29.
Sonda en `/var/tmp/exagent-session-health.zZlt9n`.

**2026-11-22 — reinicio supervisado con identidad generada.** Tras revisión
independiente, Server y Session generan el ID en la especificación del hijo.
Al reiniciar con ETS se recuperaron el historial y el uso del Server, así
como el turno y el estado compartido de Session. Una aprobación pendiente
se completó con dos peticiones, un efecto y el evento final en la
suscripción original. En OTP 29 pasaron 125 casos distintos de identidad,
persistencia, supervisión y continuaciones. Sonda en
`/var/tmp/exagent-supervised-id.IUTqvj`.

**2026-11-22 — recuperación de una escritura de memoria en el paquete Hex.**
Un consumidor compilado desde el TAR en Elixir 1.18.4/OTP 28 rechazó una
edición por cuota y perdió el acuse de la siguiente después del commit en
PostgreSQL 17.4. Tras reiniciar PostgreSQL y abrir otra VM, el host verificó
el recibo, la versión y el contenido, reconcilió el efecto y completó la
ejecución con tres peticiones al modelo y una escritura en total. En otro
control, sobrescribir el mismo texto avanzó la versión de 3 a 4 con dos
lecturas idénticas. El modelo fue local y las dependencias procedían de la
caché. En OTP 29 pasaron 2.865 pruebas offline (33 excluidas) en nueve
particiones. Recibo en `.exagent-local/checks/20261122T043359Z-3507656` y sonda en
`/var/tmp/exagent-memory-integration.hS5ltc`.

**2026-11-22 — cuotas de edición antes de copiar el archivo.** En un archivo
de 8 MB sembrado por el host, rechazar una inserción o una sustitución
reservaba otro binario de unos 16 MB. La sonda en OTP 29 dejó de observar
esa asignación al comprobar las cuotas sobre las partes. Tras la revisión
independiente, 194.040 operaciones coincidieron con la versión anterior en
contenido y diagnóstico. En dos POST locales, ReqLLM recibió dos rechazos,
la confirmación de una edición que redujo el archivo y el texto leído de
ETS. Pasaron 153 pruebas focales y tres del backend en PostgreSQL 17.4.
En esa base se verificó también que un rechazo conserva la versión y que
acortar el archivo guarda exactamente los bytes esperados. Sonda en
`/var/tmp/exagent-memory-edit.byghDx`.

**2026-11-22 — fallo al seleccionar el ámbito de memoria.** Tras revisión
independiente, un `throw` o `exit` del selector produce un fallo confirmado
con la clase del error. En ETS se verificaron cero cargas y escrituras, una
petición al modelo y un registro durable `:claimed`. El caso de un
`GenServer.call/3` a un servicio ausente también omitió los argumentos en
`RunError`. Matar la tarea de la herramienta siguió produciendo un
resultado `:unknown`. Pasaron 151 pruebas focales en OTP 29.
Sonda en `/var/tmp/exagent-memory-scope.g7yz4P`.

**2026-11-22 — errores lanzados por backends de memoria.** Tras la revisión
independiente, Memory conserva el término lanzado en el error que devuelve
al host. Con ETS, un `throw` durante una lectura permitió al agente
continuar. Tras un commit, el mismo mecanismo dejó una escritura, una
petición y una continuación incierta con la razón pública
`:memory_write_unconfirmed`. La prueba incluye un acuse perdido con forma
de conflicto. Pasaron 151 pruebas de memoria, herramientas, núcleo y
continuaciones en OTP 29. Sonda en `/var/tmp/exagent-memory-throw.AW73py`.

**2026-11-22 — páginas de memoria sin recuento previo del archivo.**
Tras revisión independiente, `view` localiza la primera línea con el cursor
de `insert` y formatea la página desde ese byte. En OTP 29, diez consultas
por ETS a las tres primeras líneas de un archivo de 200.001 líneas pasaron
de 129–131 a 14 ms. Diez lecturas de la última página pasaron de 310–314
a 142–147 ms. El backend sigue validando el ámbito completo. Coincidieron
33.948 vistas y 605.160 inserciones con la versión anterior. En dos POST
locales de ReqLLM se comprobaron la primera página, la última y el
diagnóstico de un inicio fuera de rango. Pasaron 150 pruebas focales.
Evidencia en `/var/tmp/exagent-memory-view.YsHFwz`.

**2026-11-22 — inserción en archivos de memoria con muchas líneas.** En ETS,
una inserción en un archivo con 200.001 líneas, un índice inválido y el
rechazo por tamaño agotaban un heap de 500.000 palabras. Tras la revisión
independiente, el comando localiza el corte por bytes y las tres operaciones
terminan con el resultado esperado. Coincidieron los bytes y diagnósticos de
55.776 combinaciones con la implementación anterior. Un agente insertó dos
líneas UTF-8 y leyó la página modificada en tres peticiones. Pasaron 149
pruebas focales en OTP 29. Sonda en `/var/tmp/exagent-memory-insert.6kXJnW`.

**2026-11-22 — comprobación de claves JSON en herramientas y MCP.** Tras la
revisión independiente, ambos decodificadores comparan el número de claves
del mapa con el de pares del objeto. En dos tandas por versión, la mediana
de cinco muestras para decodificar 300 respuestas MCP con 96 filas pasó
de 30,6–30,8 a 24,1–24,3 ms (OTP 29). El diseño recoge el coste medido en
objetos inválidos con claves muy repetidas. Los resultados y errores de
211 documentos coincidieron en cinco interfaces. En un run con RepeatGuard,
el mapa y el JSON con una clave escapada produjeron dos recibos y el aviso
en la tercera petición. Pasaron 297 pruebas focales. Sonda en
`/var/tmp/exagent-json-keys.gl4lLR`.

**2026-11-22 — entrega al Server de un resultado de Jobs.** Un trabajo
bloqueado, su resultado terminal y una segunda entrega de la lectura antigua
provocaban tres peticiones de ReqLLM al servidor HTTP local. Tras la revisión
independiente, las dos lecturas `:running` devuelven `:job_running` y solo
el recibo terminal abre un turno. Los textos terminales coincidieron byte
por byte en cinco casos, incluido un éxito sin resultado. Pasaron 140 pruebas
focales de Jobs, Server y continuaciones en OTP 29. Sonda en
`/var/tmp/exagent-running-notice.qSsXW5`.

**2026-11-22 — integración de Judge y Eval.** Pasaron 2.858 pruebas en
nueve particiones offline con OTP 29 (33 excluidas, 242 s de suite), ExDoc y
el aislamiento del paquete. El TAR `819fa9ae28f9` coincide byte por byte
con la captura de las particiones. Instalado en OTP 28, un agente pidió
aprobación, ejecutó la herramienta una vez y sometió la respuesta a dos
revisiones, una de salida y otra de Eval. La puntuación plana aprobó y la
anidada produjo un error de calificación. Con tres peticiones permitidas,
la validación se detuvo antes de enviar el recordatorio al respaldo HTTP y
Eval registró el fallo del agente. Recibo en
`.exagent-local/checks/20261122T034248Z-3284935`; sonda en
`/var/tmp/exagent-review-integration.HfA5SK`.

**2026-11-22 — puntuaciones explicadas al componer evaluadores.** Al envolver
un resultado de `Eval.contains/1` en otro par, el informe perdía el detalle
del término ausente y daba dos casos por aprobados. Tras la revisión
independiente, el informe señala el caso mal formado como error de calificación.
Al combinar ambas razones en un solo par volvieron a pasar los dos casos y
el informe identificó el término ausente. Pasaron las 105 pruebas focales en
OTP 29. Sonda en `/var/tmp/exagent-eval-score-shape.IPz5ia`.

**2026-11-22 — segundo intento de un veredicto de Judge.** El validador
aceptaba un borrador al repetir el estado inicial de un revisor cuya segunda
respuesta era FAIL. El reintento de formato usa ahora el modelo devuelto por
la primera petición. La sonda cubrió validación, aprobación, dos casos de Eval
y el límite compartido de peticiones. Con ReqLLM y un servidor HTTP local,
el segundo POST llevó el recordatorio y el tercero revisó la respuesta
corregida. Pasaron 248 pruebas focales en OTP 29. Evidencia en
`/var/tmp/exagent-verdict-retry.U2NZMi`.

**2026-11-22 — configuración del callback de aprobación.** Un veredicto ASK
quedaba sin consulta humana cuando el host escribía `:escalation`. Al repetir
`:escalate`, se invocaba el primer callback. Tras la revisión independiente,
el constructor rechaza ambas configuraciones. Con `Keyword.merge/2`, el
callback de sustitución recibió la llamada una vez. ReqLLM hizo tres
peticiones para las tres configuraciones válidas y cero para las tres
inválidas en la sonda local. Pasaron 147 pruebas focales en OTP 29.
Evidencia en `/var/tmp/exagent-approval-options.0pnsgA`.

**2026-11-22 — criterios y políticas de revisión válidos al construir.**
Con un criterio mal codificado, el validador aceptaba el borrador sin enviar
la revisión. Tras la revisión independiente, los tres constructores rechazan
bytes inválidos y texto en blanco, incluido el espacio Unicode U+3000. Tres
peticiones de ReqLLM a un servidor local conservaron exactamente el criterio
o la política con su indentación, tilde y saltos de línea. Pasaron 207 pruebas
focales en OTP 29. Evidencia en `/var/tmp/exagent-review-text.nPnVvd`.

**2026-11-22 — integración previa de Eval e historiales con omisiones.**
Las nueve particiones pasaron con 2.855 pruebas y 33 exclusiones en 241 s.
El paquete final coincidió byte por byte con la captura probada. Pasaron
ExDoc, enlaces y aislamiento del paquete. Recibo en
`.exagent-local/checks/20261122T032037Z-3187092`.

**2026-11-22 — costes de evaluaciones pequeñas en consola.** Dos tokens
de entrada producían un coste estimado de 0,002 céntimos y el informe
mostraba cero. Tras la revisión independiente, se ven 0,002 céntimos en
un intento y 0,004 en dos. La sonda cubrió 24 totales en ejecuciones
exitosas y fallidas, incluidos un entero superior a 2⁵³ y otro superior
al rango de coma flotante. Pasaron 80 pruebas focales en OTP 29.
Evidencia en `/var/tmp/exagent-eval-cost-display.7Ficwx`.

**2026-11-22 — empates en la comparación de evaluaciones.** El ejemplo de
CI rechazaba un empate entre 1/3 y 3/9 intentos aprobados en los casos
comunes. Tras la revisión independiente, la comparación usa los aciertos
enteros antes de dividir. El mismo empate dio cero en ambos sentidos,
también al añadir y retirar casos. Coincidieron 2.000 comparaciones con el
cálculo por recuentos y se detectó una caída inferior a 10⁻¹⁶ en una sonda
de resúmenes. Pasaron 97 pruebas focales y el ejemplo ejecutable de la guía.
Evidencia en `/var/tmp/exagent-eval-balanced.zdAIy3`.

**2026-11-22 — estado del efecto en historiales con omisiones.** Una
herramienta devolvió `:unknown`; al perder el campo `status` de su retorno
marcado, el snapshot lo cargaba y Eval puntuaba un éxito. Tras la revisión
independiente, el lector rechaza esa combinación. Se comprobaron los seis
estados, dos tipos de retorno y los marcadores de uso y contenido. Pasaron
141 pruebas focales y la lectura y reexportación de historiales de
v0.1.0 y v2.3.0. Evidencia en `/var/tmp/exagent-omitted-status.NKAtB1`.

**2026-11-22 — Eval conserva las confirmaciones dentro de su turno.**
Tras la revisión independiente, una parte de usuario cierra el lote para
`tool_called/2` con filtro de estado. Dos chats reutilizaron el mismo ID.
El único pedido consultado fue el 7. Al recortar el historial, el informe
atribuía el éxito al 9. Se verificaron ambos órdenes de usuario y recibo,
los seis estados y un nuevo lote con el ID reutilizado.
Evidencia en `/var/tmp/exagent-eval-user-boundary.QCCvFK`.

**2026-11-22 — integración previa de contexto y búsqueda de herramientas.**
Con las ventanas por turno, la correlación de resultados abreviados y el
estimador de JSON, pasaron 2.852 pruebas offline en nueve particiones
(241 s, 33 exclusiones), ExDoc, sus enlaces y el aislamiento del paquete.
El TAR final coincidió byte por byte con el de la captura de la suite.
Recibo en `.exagent-local/checks/20261122T030049Z-3098225`.

**2026-11-22 — estimación de contexto con resultados estructurados.**
Tras la revisión independiente, el contador mide los bytes de la iodata de
Jason. En OTP 29, medir 200 filas con texto escapado pasó de 4,09–4,13 a
3,33–3,35 ms en la comparación A/B/B/A. Coincidieron 1.015 estimaciones,
diez decisiones en los bordes y los cuatro cuerpos HTTP de ReqLLM con
un historial de 420 intercambios. En la sonda con 120 intercambios, crear
la proyección resumida completa siguió alrededor de 12 ms. Pasaron 154
pruebas focales. Evidencia en `/var/tmp/exagent-context-estimate.zHL23a`.

**2026-11-22 — correlación de resultados abreviados en Tool.Search.**
Dos chats reutilizaron un ID. Al recortar la segunda llamada, Search ofrecía
una herramienta de la primera búsqueda aunque ésta ya había terminado.
La corrección consume solo el ID resuelto y respeta el orden de las partes
de usuario. Una respuesta estructurada conserva sus nombres tras el recorte.
Verificación tras revisión independiente: 160 pruebas focales en OTP 29,
comparación de las definiciones y su orden en 1.200 historiales válidos
y sondas de recorte en vivo e importado. Evidencia en
`/var/tmp/exagent-search-receipts.BnLa4q`.

**2026-11-22 — conservar turnos completos al compactar.** Tras la revisión
independiente, `keep_recent: {:turns, n}` conserva el tramo desde la
petición de usuario que inició el más antiguo de los turnos protegidos.
En un Server con una skill y RepeatGuard, el usuario indicó Madrid y una
herramienta actualizó la ruta a Valencia en el mismo turno. Con un turno
protegido, el POST de ReqLLM incluyó el resumen del trabajo anterior,
Madrid, los tres recibos en orden y un aviso de repetición. El lector
respondió Valencia tanto en vivo como tras importar JSON. Se contrastaron
2.015 ventanas con el límite de mensajes equivalente, incluida una petición
de usuario dentro de un lote de herramientas. Se comprobó la reconstrucción
del memo al cambiar de política y el efecto de anteponer notas sintéticas.
Pasaron 227 pruebas focales y ExDoc con enlaces en OTP 29.
Evidencia en `/var/tmp/exagent-skill-projection.RjMdSf`.

**2026-11-22 — integración previa de compactación y RepeatGuard.** Las
nueve particiones pasaron con 2.848 pruebas y 33 exclusiones en 242 s.
Pasaron también la compilación estricta, ExDoc, sus enlaces y el aislamiento
del paquete. El TAR final coincidió byte por byte con la captura de las
particiones. Recibo en `.exagent-local/checks/20261122T023934Z-3004897`.

**2026-11-22 — avisos en la posición canónica de la llamada.** Tras la
revisión independiente, RepeatGuard usa la posición del mensaje en el
turno activo y reserva la comparación de respuestas completas para
proyecciones reescritas con avisos. En dos tandas locales de 40 llamadas
vigiladas con 32 KiB de razonamiento por respuesta, la mediana del run
pasó de 150,8–151,5 a 122,5–122,8 ms con argumentos repetidos y de
135,0–136,4 a 124,2–125,1 ms cuando iban cambiando. Con todas las llamadas
excluidas, el run se mantuvo entre 120 y 122 ms. Coincidieron los 9.180
estados comparados y los ocho cuerpos HTTP de ReqLLM con y sin compactación.
Un run con argumentos corregidos produjo un solo aviso en memoria y tras
restaurar JSON. Pasaron 135 pruebas focales en OTP 29. Evidencia en
`/var/tmp/exagent-repeat-positions.llcRVq`.

**2026-11-22 — coste de validar una proyección compactada.** Tras la
revisión independiente, el resumidor integrado valida una vez cada
proyección aceptada. Para 420 intercambios y 150 recibos retenidos,
las medianas de dos tandas en OTP 29 pasaron de 5,32–5,48 a 2,61–2,65 ms
al crear el resumen y de 5,45–5,48 a 3,34–3,48 ms al reutilizarlo.
Coincidieron los resultados y callbacks de 600 casos y el cuerpo HTTP de
ReqLLM antes y después. Un recibo reciente con claves ambiguas siguió
impidiendo la proyección, incluso con el resumen en caché. Pasaron
151 pruebas focales y ExDoc con sus enlaces. Evidencia en
`/var/tmp/exagent-compaction-validation.JROO8v`.

**2026-11-22 — cronología del primer turno con instrucciones.** En un
Server que registraba cambios de ruta, el tercer POST de ReqLLM enviaba
Valencia antes de Madrid y el lector respondía Madrid. Tras la revisión
independiente, el modelo recibió primero las instrucciones, luego Madrid,
la actualización a Valencia y la pregunta. El resultado fue Valencia con
y sin memo, tanto en vivo como al importar el historial JSON. Un memo de
la versión anterior reutilizó una entrada compatible y reconstruyó otra
que cruzaba una instrucción intercalada. Ambas aceptaron después una
actualización a Vigo. Las 1.250 combinaciones de historial y ventana
coincidieron con la selección esperada y pasaron 162 pruebas focales
en OTP 29. La restauración de skills conserva su posición al comienzo
de la proyección. Evidencia en `/var/tmp/exagent-summary-order.qP9l8u`.

**2026-11-22 — memoria retenida por los resúmenes en caché.** Tras la
revisión independiente, el memo guarda el texto separado del binario de
origen. Ocho consultas a cuatro conversaciones reutilizaron los mismos
cuatro resúmenes de 192 bytes. Después de la recolección de basura, el
proceso del memo pasó de retener cuatro búferes de 2 MiB a retener cero
de esos búferes en OTP 28 y 29. Tanto Req como ReqLLM entregaron una
porción de un cuerpo HTTP de 2.097.495 bytes y el memo guardó 192 bytes.
Pasaron 77 pruebas focales en OTP 29 y 174 sobre el paquete en OTP 28.
La integración previa detectó un enlace de la guía a `Summary.compact/2`
sin destino público en ExDoc. La función ya tiene documentación propia y
se comprobó el enlace generado. Evidencia en
`/var/tmp/exagent-integrated-compaction.EKf7tg`.

**2026-11-22 — plazo disponible para el modelo de resumen.** Un callback
instalado al arrancar el Server puede recibir el plazo efectivo de cada chat
y pasarlo a su propio run. Con ReqLLM y HTTP local, el chat con 250 ms
de plazo pasó de esperar 861 ms a devolver el error en 254 ms. La receta de
la guía reservó 100 ms de un total de 600 y el modelo principal completó con
el historial íntegro después de vencer el resumen. Con sólo 80 ms, el
resumidor evitó el POST. Se verificaron el plazo heredado, la llamada directa
sin plazo, la reutilización y la fusión de resúmenes. Pasaron 172 pruebas
focales y 21 documentales en OTP 29, y 173 sobre el paquete en OTP 28.
Evidencia en `/var/tmp/exagent-summary-callback.RfgCQt`.

**2026-11-22 — plazo del run al compactar con un memo ocupado.** Con un
plazo de 200 ms y la lectura suspendida hasta los 900 ms, el resumidor
arrancaba 701 ms después del vencimiento. La lectura corregida devolvió
`:deadline_exceeded` en 202 ms sin llamar al resumidor ni al modelo. Una
escritura suspendida devolvió el mismo error en 201 ms y llenó el memo al
reanudarlo. Un contador lento tampoco inició un resumen fuera de plazo.
Las pruebas de lectura y escritura dejan el memo suspendido hasta que retorna
el run. Pasaron 163 pruebas focales y 21 documentales en OTP 29, y 172
sobre el paquete en OTP 28. Evidencia en `/var/tmp/exagent-memo-deadline.xcykKr`.

**2026-11-22 — capacidad explícita en Compaction.Memo.** Con `max_entry: 1`
el almacén arrancaba y conservaba los resúmenes de tres conversaciones.
Repetir `:max_entries` con los valores 3 y 1 también dejaba tres entradas.
El arranque rechaza ahora ambas configuraciones y el nombre duplicado antes
de crear un hijo. Con capacidad uno, la secuencia A, B, C, A volvió a
resumir A y el almacén conservó una sola entrada. Se comprobó el arranque
supervisado con nombre local, global y vía Registry en OTP 29 y 28. Pasaron
144 pruebas focales y 21 documentales en OTP 29, y 170 sobre el paquete
en OTP 28. Evidencia en `/var/tmp/exagent-memo-options.rOpGcX`.

**2026-11-22 — identidad de argumentos en RepeatGuard.** Un adaptador local
alternó claves átomo y string para el mismo identificador anidado. En vivo
faltaba el aviso al segundo intento, mientras que al reproyectar el mismo
prefijo desde JSON sí aparecía. Con las dos representaciones recomendadas
en la guía, el modelo de prueba recibió el aviso y terminó con tres
peticiones y dos ejecuciones de herramienta. El fragmento publicado rechazó
también una colisión de claves. Se comprobó con y sin streaming en OTP 29 y
28. Se difiere normalizar todos los argumentos en cada petición. En dos
tandas locales con 24 llamadas de 64 KiB, esa variante elevó la mediana del
run de 43–44 ms a 55–56 ms. Pasaron 62 pruebas focales y 21 documentales.
Evidencia en `/var/tmp/exagent-repeat-args.r3WOgh`.

**2026-11-22 — opciones duplicadas en OutputLimit.** Al añadir opciones
generales tras las de la herramienta, repetir `:max_bytes` o `:tools` dejó
pasar 1.024 bytes al modelo y al historial. Tras la revisión independiente,
el constructor rechaza las cuatro claves si se repiten y sigue aceptando
mapas y enumerables de pares únicos. Se verificó que una clave desconocida
detiene la enumeración en ese punto. El ejemplo de la guía, ejecutado con
un límite efectivo de 256 bytes, dejó 255 en el modelo y en el historial
restaurado. Pasaron 202 pruebas focales y 21 documentales en OTP 29, y 169
sobre el paquete en OTP 28. Evidencia en `/var/tmp/exagent-outputlimit-options.CKYeZI`.

**2026-11-22 — verificación integrada de descubrimiento y restauración.**
Con 41 esquemas de Filesystem y Playwright y callbacks locales, un hook
seleccionó `write_file` de dos coincidencias y una búsqueda de `jpeg` encontró
la captura de pantalla por la descripción de un argumento. La política denegó
la escritura y se ejecutó una captura simulada. Tras restaurar el historial
JSON, la oferta conservó su orden con el historial compactado y también al
fallar el resumidor. Reiniciar el Server con el mismo ID en ETS conservó
el historial sin repetir la captura. Pasaron ambos modos de respuesta en
OTP 29 y sobre el paquete en OTP 28, además de 71 pruebas sobre ese paquete.
La suite offline de nueve particiones terminó en 238 s con 2.837 pruebas
aprobadas y 33 excluidas. El TAR `e045842b0c0e` coincidió byte a byte con
el de la captura. Pasaron formato, compilación estricta, sondas, ExDoc con
enlaces y aislamiento. Recibo en `.exagent-local/checks/20261122T013429Z-2724402`
y escenario en `/var/tmp/exagent-search-integration.tSak33`.

**2026-11-22 — herramientas descubiertas con claves átomo.** Un hook redujo
dos coincidencias a `list_logs`. Según la clave usada en la cabecera o en
la entrada, el turno siguiente ofrecía ambas herramientas o ninguna. El
historial restaurado ofrecía sólo la solicitada. El buscador lee ahora los
dos campos de los mapas planos y respeta la lista vacía. Diez escenarios
comparan la oferta en vivo con la restaurada y comprueban la ejecución
de la herramienta seleccionada en los casos con coincidencias. Dos controles
con structs comprueban que los campos excluidos de su JSON tampoco cargan
herramientas en vivo. Los escenarios pasaron en OTP 29 y 28, con y sin
streaming. Pasaron 152 pruebas focales, 21 documentales y 71 sobre el
paquete en OTP 28. Evidencia en `/var/tmp/exagent-search-keys.4SQcOe`.

**2026-11-22 — conservar los nombres de una búsqueda preparada por un hook.**
El modelo pidió `read_file`, el hook buscó `archive_file` y el resultado
abreviado hizo que la petición siguiente ofreciera `read_file`. La misma
discrepancia apareció al restaurar el historial JSON. Se corrigió la guía
con una configuración que conserva el resultado estructurado y limita las
demás herramientas del inventario. El ejemplo publicado ofreció `archive_file`
en ambos turnos y redujo a 255 bytes los resultados de 1.024 bytes de una
herramienta regular y otra diferida. Se ejecutó en OTP 29 y OTP 28. Pasaron
24 pruebas de Search y OutputLimit, 21 de documentación y ExDoc con sus
enlaces. Evidencia en `/var/tmp/exagent-search-history.4a1o4F`.

**2026-11-22 — búsqueda local en catálogos de herramientas.** Con 984
herramientas construidas a partir de los 41 esquemas de Filesystem y
Playwright, la mediana de buscar `browser click` pasó de 475–498 a
215–218 µs. Pedir 40 nombres exactos con límite de cinco pasó de
384–396 a 64–65 µs. Una consulta de 50 palabras sin coincidencias pasó de
1,59–1,64 a 1,66–1,77 ms. Son medidas del buscador en OTP 29. En OTP 29 y
28 coincidieron los resultados completos de 9.243 comparaciones por versión,
con tres formatos de índice y tres límites. Un agente local reconstruyó la
misma oferta tras truncar resultados y restaurar el historial JSON. Pasaron
158 pruebas focales en OTP 29 y 70 sobre el paquete en OTP 28, el formato
y ExDoc con sus enlaces. Evidencia en `/var/tmp/exagent-search-ranking.Pl6wtS`.

**2026-11-22 — identidad del paquete en la suite particionada.** En una copia
local, dos particiones leyeron la guía capturada y pasaron. El TAR final
contenía una edición posterior de la guía y el control anterior dio éxito.
Tras revisión independiente, `bin/check --partitions` empaqueta también la
primera copia antes de lanzar las pruebas. Compara ambos archivos de Hex
byte a byte antes de probar el aislamiento. Así se usa la selección real de
Hex sin duplicar el inventario de `mix.exs`. Las copias conservan los modos
de los archivos, que también forman parte del TAR. Evidencia de los casos
de deriva en `/var/tmp/exagent-check-tar.nE4ofS`.

**2026-11-22 — verificación integrada de compactación, skills y RepeatGuard.**
En un run de cuatro peticiones, cargar una skill habilitó una herramienta
que se ejecutó dos veces. El modelo recibió el aviso de repetición y las
instrucciones restauradas una sola vez. Tras exportar e importar el historial
JSON, el siguiente turno respondió con la ruta actualizada, Valencia. Con
el resumidor indisponible obtuvo la misma respuesta usando el historial
íntegro. Las nueve particiones offline pasaron en 240 s (2.836 pruebas
aprobadas y 33 excluidas). Pasaron formato, compilación estricta, sondas,
ExDoc con enlaces y aislamiento del paquete. Los nombres y contenidos de
los 212 archivos del TAR `d9319afdd96d` coincidieron con la captura de la
suite. En Elixir 1.18.4 / OTP 28 el escenario pasó con y sin SDK OpenTelemetry
y pasaron las 23 pruebas de instrumentación con el SDK. Recibo en
`.exagent-local/checks/20261122T005856Z-2548772` y sonda en
`/var/tmp/exagent-projection-integration.anecaJ`.

**2026-11-22 — coste de herramientas excluidas en RepeatGuard.** Tras
revisión independiente, el recuento omite las respuestas sin llamadas
vigiladas y conserva todas las apariciones de las que sí pueden generar un
aviso. En dos tandas por versión, un run local de 40 llamadas con 32 KiB
de razonamiento por respuesta, tres vigiladas y 37 excluidas, pasó de
129,6–130,3 ms a 118,7–119,3 ms de mediana. Al vigilar las 40, el tiempo
se mantuvo en torno a 148 ms. Se compararon las partes de las 41 peticiones
con y sin compactación, sus avisos y las 40 ejecuciones. Coincidieron además
9.000 combinaciones de historial, filtro y proyección en OTP 29 y OTP 28.
Pasaron 169 pruebas focales en OTP 29 y 95 sobre el TAR en OTP 28, el
formato y ExDoc con enlaces. Evidencia en
`/var/tmp/exagent-repeat-unwatched.dOQyru`.

**2026-11-22 — límite de bytes al construir las herramientas de skills.**
Una errata o un límite duplicado en `Skills.tools/2` permitía que tanto
`load_skill` como `read_skill_file` devolvieran 65 bytes pese a haberse
pedido 64. Tras revisión independiente, ambas configuraciones se rechazan al
construir las herramientas. Un límite válido de 64 rechazó ese contenido UTF-8
y uno de 65 lo aceptó. La guía muestra cómo instalar las herramientas con ese
presupuesto y conservar la activación de la skill. Su ejemplo se ejecutó con
un modelo local. Pasaron 142 pruebas focales y 21 documentales en OTP 29,
95 sobre el TAR en OTP 28, el formato y ExDoc con enlaces. Evidencia en
`/var/tmp/exagent-skill-size-options.7phmdG`.

**2026-11-22 — inventario parcial al cargar una skill.** `load_skill`
omitía una referencia legible sin aviso cuando agotaba las 2.000 entradas
en el último directorio o dejaba una carpeta pendiente por profundidad.
La compactación restauraba el mismo índice. Tras revisión independiente,
los dos cortes producen la marca existente, incluso si queda sola. Un árbol
completo con 2.000 entradas y un archivo a ocho directorios de profundidad
se comprobaron como controles independientes. Las dos regresiones usan la
API pública y el presupuesto real. Pasaron siete escenarios de carga y
restauración en OTP 29 y sobre el TAR en OTP 28, 140 pruebas focales, 21
documentales y 93 sobre el paquete, además del formato y ExDoc con enlaces.
Evidencia en `/var/tmp/exagent-skill-list.4MOgZV`.

**2026-11-22 — cronología de un resumen reutilizado entre turnos.**
En dos llamadas a `ExAgent.run/3`, el usuario indicó Madrid y una herramienta
actualizó la ruta a Valencia. La siguiente consulta devolvió Madrid con memo y
Valencia al reconstruir desde el historial. Ocurría tanto al fusionar el resumen
como al reutilizarlo. Tras revisión independiente, el memo comprueba que las
posiciones cubiertas sigan siendo las primeras elegibles. Los dos umbrales
devolvieron Valencia sobre el paquete corregido. La siguiente consulta reutilizó
el resumen correcto y una instrucción intercalada siguió permitiendo la fusión
incremental. El coste de reconstruir y la actualización de memos vivos se
detallan en el changelog. Pasaron 149 pruebas focales y 21 documentales en
OTP 29, 91 sobre el TAR en OTP 28, el formato y ExDoc con sus enlaces.
Evidencia en `/var/tmp/exagent-memo-order.ENLbvp`.

**2026-11-22 — selección de mensajes para compactación.** Con 6.000 llamadas
y sus resultados (12.001 mensajes), la mediana local de selección pasó de
2,23–2,43 ms a 1,68 ms. La petición bajo el umbral pasó de 4,28–4,53 ms a
3,87–4,07 ms. Al generar el resumen completo la diferencia quedó dentro de la
variación observada. Tras la revisión independiente, un barrido diferencial
de 14.500 combinaciones de historial y ventana reprodujo los mismos índices,
mensajes retenidos y errores, incluidas ventanas que cortan lotes paralelos.
En `ExAgent.run/3` se resumieron 599 de 600 intercambios, se entregó el
último completo y se conservó el historial canónico. Pasaron las nueve
particiones offline en OTP 29 (2.830 pruebas, 33 excluidas, 241 s), ExDoc
con enlaces y el aislamiento del paquete. Los 212 archivos del TAR coincidieron
con las fuentes verificadas. En OTP 28 pasaron 89 pruebas sobre ese TAR, el
mismo caso público y las 14.500 comparaciones.
Recibo en `.exagent-local/checks/20261122T003210Z-2432965` y mediciones en
`/var/tmp/exagent-compaction-groups.Pud5gb`.

**2026-11-22 — esquema nativo en el umbral de compactación.** En un POST
local de ReqLLM, el esquema de salida ocupaba 430 bytes. Los mensajes
sumaban 340 tokens según el estimador. Con umbral 447 se compactaba el
modo herramienta y se enviaba el historial entero en modo nativo. Tras
revisión independiente, el modo nativo cuenta también los 108 tokens
estimados del esquema. A 447 envió el resumen y a 448 conservó el historial.
Ambas peticiones enviaron el mismo esquema y devolvieron el resultado tipado.
Se verificaron además la suma con una herramienta, la autoridad del contador
personalizado y la fusión de un resumen guardado. Pasaron 123 pruebas
offline y 21 documentales en OTP 29, 55 sobre el TAR en OTP 28, el formato
y ExDoc con enlaces. Evidencia en `/var/tmp/exagent-native-compaction.8urt7h`.

**2026-11-22 — resumen vacío en una conversación compactada.** Un agente
resumidor local devolvió espacios y un salto de línea. El agente principal
perdió el recibo R-73 de su petición y el memo guardó el resumen en blanco.
Tras revisión independiente, el principal recibió la proyección original,
respondió R-73 y el memo quedó vacío. Una actualización con una entrada en
blanco creada por el código anterior la regeneró una vez y reutilizó el
texto correcto en la consulta siguiente. Si una fusión devuelve sólo blancos,
el resumen válido anterior sigue disponible. Pasaron 140 pruebas focales
offline en OTP 29 y 89 sobre el TAR en OTP 28, además del formato y ExDoc
con enlaces. Evidencia en `/var/tmp/exagent-blank-summary.mjdeuP`.

**2026-11-22 — búferes retenidos por resultados estructurados.** En cuatro
consultas, un historial de 5.898 bytes mantenía vivos cuatro búferes de
2 MiB a través de claves y valores de mapas anidados en listas. Tras revisión
independiente, el mismo Server conservó los cuatro resultados, con sus
claves de 160 bytes y valores de 200, y liberó los cuatro búferes. Ante
1.200 referencias a la misma porción se observó una sola copia de 400 bytes.
Se eligió comprobar primero si hay porciones, porque reconstruir siempre
penalizaba las respuestas ordinarias. El recorrido aún cuesta tiempo. En
dos tandas por versión con 256 mapas y dos peticiones locales, las medianas
en OTP 28 y 29 pasaron de 671–687 a 725–734 µs. Pasaron 158 pruebas focales
y 21 documentales en OTP 29 y 66 sobre el TAR en OTP 28, además del
formato y ExDoc con sus enlaces. Evidencia en
`/var/tmp/exagent-structured-slices.0HqvA3`.

**2026-11-22 — retorno sin contenido al importar un historial.** Al quitar
la clave `content` del resultado de una consulta de existencias, el snapshot
se restauraba y el siguiente modelo recibía un retorno exitoso con `nil`.
Tras revisión independiente, el lector rechaza ese historial antes de
despachar. En la misma prueba pasaron el valor íntegro, el nulo explícito
y el texto literal. Un retorno con marcador válido siguió siendo legible
para diagnóstico. Se restauraron y reexportaron los bytes producidos por
los serializadores de v0.1.0 y v2.3.0, incluido el estado ausente en el
primero. Pasaron 174 pruebas offline en OTP 29 y 111 sobre el TAR en OTP 28,
el formato y ExDoc con sus enlaces. Evidencia en
`/var/tmp/exagent-return-content.U3ZFE8`.

**2026-11-22 — verificación integrada de Eval y reanudación tras aprobación.**
Las nueve particiones terminaron en 241 s con 2.827 pruebas aprobadas y 33
excluidas. Pasaron también el formato, las sondas, ExDoc, sus enlaces y el
aislamiento del paquete. Los 212 archivos del TAR `4cf4f1548deb` coincidían
con la captura de las pruebas. En un consumidor local con Elixir 1.18.4 y
OTP 28 pasaron las 96 pruebas de Eval y validadores. En ese mismo TAR la
sonda observó 24 historiales al empezar a puntuar y uno al esperar al último
evaluador. Recibo en `.exagent-local/checks/20261121T235811Z-2287684`.

**2026-11-21 — liberar el historial de casos ya puntuados.** Al esperar al
último evaluador de una suite de 24 casos con concurrencia uno, el proceso
de Eval conservaba 24 binarios privados de 1.048.573 bytes. Tras revisión
independiente, el runner construye cada entrada del informe al recibir sus
notas en orden. Después de GC conservaba un solo binario en el mismo punto,
tanto en OTP 28 como en OTP 29. Al empezar a puntuar conservaba los 24 en
ambas variantes. Cada evaluador leyó su historial y el informe conservó
los resultados y contadores. Sonda en
`/var/tmp/exagent-eval-scored-history.8yqjjw`.

**2026-11-21 — vencimiento durante la observabilidad tras aprobación.**
En la partición 9, el run agotó los 700 ms antes de llegar al callback del
siguiente modelo. El test pretendía retener ese callback y verificar los
efectos y el registro al soltarlo después del vencimiento. Desde el inicio
de la reanudación hasta el callback se midieron entre 322 y 335 ms en la
prueba focal. Tras revisión independiente se conceden 2.000 ms en las dos
filas que retienen la preparación de la petición al modelo tras ejecutar
las herramientas aprobadas.
La prueba sigue comprobando el vencimiento real del presupuesto o del lease.
Primer resultado integrado en `.exagent-local/checks/20261121T235326Z-2265258`.

**2026-11-21 — argumentos y resultado de la misma llamada en Eval.**
En un lote con los pedidos 7 y 9, las comprobaciones independientes
«se solicitó el 9» y «un pedido tuvo éxito» aprobaban incluso cuando sólo se
había ejecutado el 7. Tras revisión independiente, `tool_called/2` permite
filtrar los retornos por estado y los argumentos de su propia llamada.
La sonda registró una ejecución por lote y la nota de éxito del pedido 9
cambió al cambiar cuál se permitía. La prueba de historial cubre retornos
en orden inverso, peticiones divididas e IDs reutilizados tras exportar e
importar JSON. El estado acredita el retorno observado por ExAgent. Los
efectos de negocio requieren su propio recibo. Pasaron 113 pruebas focales
y 21 pruebas documentales en OTP 29, 95 pruebas sobre el TAR en OTP 28,
el formato y ExDoc con sus enlaces. Evidencia en
`/var/tmp/exagent-eval-receipts.KXOhh5`.

**2026-11-21 — opción obligatoria ausente al construir un revisor.**
En los constructores de revisión de Eval, validación de salida y aprobación
de herramientas, el mensaje de una opción ausente mostraba opciones del
host. En los tres casos con modelo, el campo `term` de la excepción
conservaba también la credencial ficticia de ReqLLM, aunque el formateador
del modelo la ocultaba. Tras revisión independiente, los seis casos
conservan la clase `KeyError` y la clave ausente, con `term: nil`. La
comparación de quince controles conservó la construcción válida, el orden
de los errores y los diagnósticos de valores presentes pero inválidos.
Pasaron 115 pruebas offline en OTP 29, 93 contra el TAR en OTP 28,
el formato y ExDoc con enlaces. Evidencia en
`/var/tmp/exagent-reviewer-options.GqmC6p`.

**2026-11-21 — selección del revisor y límite de transcripción en Eval.**
Con una errata en `:max_transcript_bytes` o con esa clave repetida, un
revisor local recibió 4.182 bytes de transcripción y vio un marcador de
prueba que quedaba fuera con el límite previsto. Tras revisión independiente,
`Eval.judge/1` rechaza claves desconocidas o duplicadas al construirse.
Con `Keyword.merge/2` se llamó al segundo modelo seleccionado, que recibió
915 bytes para un límite de 1.024 y emitió su propio veredicto. En
`Eval.matches/2` se comprobó que una errata en `:name` también podía
asignar la nota a otra métrica. Ambos constructores usan la validación
existente de Eval. Pasaron 96 pruebas offline en OTP 29, 58 de Eval sobre
el TAR en OTP 28, el ejemplo de evaluación, formato y ExDoc con enlaces.
Sonda y resultados en `/var/tmp/exagent-eval-config.OAFS5g`.

**2026-11-21 — fallos de evaluación distinguibles en CI.** Con cuatro
aciertos en cinco casos, exigir un 80 % de aprobados y cinco notas permitía
pasar la suite tanto si el quinto criterio rechazaba la respuesta como si
el evaluador lanzaba una excepción. Incluso los motivos podían ser idénticos.
Tras revisión independiente, cada resumen por nombre cuenta sus errores de
evaluación y los resultados afectados llevan `error: true`. Una aplicación
puede exigir cero errores sin cambiar el denominador ni su umbral de calidad.
Una referencia inválida de `contains` y un juez sin veredicto ahora fallan
también con umbral cero. En la sonda, el criterio legítimo conservó cero
errores y la excepción registró uno. Un informe anterior se imprimió con
los mismos bytes. Pasaron 94 pruebas offline en OTP 29 y 56 de Eval sobre
el TAR en OTP 28. También pasaron el ejemplo de evaluaciones, el formato y
ExDoc con enlaces. Evidencia en `/var/tmp/exagent-eval-grading.tjzl0X`.

**2026-11-21 — validar texto devuelto por herramientas.** Tras revisión
independiente, `Tool.validate_result/2` comprueba el UTF-8 de un resultado
binario directamente. El criterio se contrastó con la ruta anterior en 83.143
entradas tanto en Elixir 1.18.4 como en 1.20.0. Con 32 KiB de ASCII, las
medianas de dos tandas por versión en OTP 29 pasaron de 67–71 a 4,3–4,4 µs
por validación. Con un texto de controles y comillas pasaron de 1,63–1,71 ms
a 4,3 µs. Se eligió `:fast_ascii` por esas entradas, aun siendo más lento
que el algoritmo predeterminado de UTF-8 en algunas muestras multibyte.
Un run con dos peticiones, una herramienta y el hook de recorte entregó
la misma vista para ASCII, texto mixto y escapes en la comparación A/B/B/A.
Pasaron 157 pruebas focales en OTP 29 y 57 en OTP 28, formato y ExDoc con
enlaces. Evidencia en `/var/tmp/exagent-tool-text.s6YjWN`.

**2026-11-21 — temporales del aislamiento del paquete.** Dos ejecuciones
de `bin/check` habían agotado los inodos de `/tmp` al guardar el diagnóstico
de Rebar. Tras revisión independiente, la fase conserva sus archivos en la
carpeta de evidencias por defecto. Con un `TMPDIR` elegido por el host que
contenía espacios, la fase pasó y dejó allí sus archivos. También se comprobó
la selección con `TEMP`, `TMP` y `TMPDIR` vacío. Antes de la mejora de
validación de texto, `bin/check --partitions 9` completó sus nueve fases en
el recorrido predeterminado, con 2.817 pruebas aprobadas y 33 excluidas.
Las 2.389 entradas temporales de la fase quedaron junto al recibo. Los 212
archivos del TAR `2109e968d510` coincidieron con la captura probada.
Recibos en `.exagent-local/checks/20261121T232619Z-2143794` y
`/var/tmp/exagent-isolation-root.Msi9PX`.

**2026-11-21 — búsqueda en un Server vivo al actualizar desde 2.3.0.**
En OTP 28 se cargó `Tool.Search` desde la etiqueta publicada, se hizo una
búsqueda que `OutputLimit` recortó y se cargó el BEAM candidato. El
siguiente chat falló antes de llamar al modelo. Tras revisión independiente
se completan las entradas retenidas con conjuntos vacíos para los términos
ausentes. Con el TAR corregido `a6f9d5b0d12a`, el mismo Server completó
el segundo chat ofreciendo `read_invoice`. El host debe reconstruir la
capacidad para obtener los metadatos actuales y reemplazar el callback antes
de purgar su módulo. Conservar la adaptación mientras se admita ese origen
de actualización. Pasaron 55 pruebas focales en OTP 29 y 71 de Jobs, Search
y OutputLimit sobre el TAR en OTP 28, además de formato y ExDoc con enlaces.

**2026-11-21 — verificación integrada de Jobs y herramientas diferidas.**
Antes de la corrección anterior, las nueve particiones dieron 2.816 pruebas
offline aprobadas y 33 excluidas en 241 s. Los 212 archivos del TAR
`fce936f6f057` coincidieron con la captura de la suite. La fase final de
aislamiento terminó con `ENOSPC` al agotarse los inodos de `/tmp`. Se
repitió esa fase con el mismo TAR y un `TMPDIR` privado en `/var/tmp` y
pasó. En Elixir 1.18.4, un consumidor mínimo cargó los 162 módulos del
paquete y pasó 70 pruebas. Al compilar sus dependencias hubo 15 avisos de
`toml`. Con Filesystem MCP local se descubrió `directory_tree` dentro de
un catálogo de 16 herramientas y se leyó un nivel en un solo trabajo. Una
VM con OTP 29 restauró la oferta desde el historial JSON sin crear otro
trabajo. Recibos de ambas verificaciones en
`.exagent-local/checks/20261121T231522Z-2084673` y
`/var/tmp/exagent-search-jobs-tar.Q2U7N8`.

**2026-11-21 — resultados de Jobs con fragmentos JSON.** Un trabajo terminó
con éxito pero su resultado contenía un byte UTF-8 inválido y `job_status`
falló al entregarlo al modelo. Tras revisión independiente, Jobs valida los
bytes completos de cada resultado estructurado antes de recortarlo. En cinco
casos se invocó una sola vez al encoder. El modelo leyó los cinco resultados,
el fragmento válido conservó sus espacios y el Server procesó el aviso del
caso inválido con el ID original. En siete lotes por tamaño, la mediana por
`start/4` más `wait/3` para listas de mapas de 79.893 y 1.008.895 bytes
pasó de 439 a 747 µs y de 8,98 a 13,62 ms respectivamente. Para un mapa de
39 bytes fue de 15 µs en ambas versiones. Son mediciones locales en OTP 29.
Pasaron 170 pruebas offline, compilación estricta, formato y ExDoc con
enlaces. Sondas y salidas en `/var/tmp/exagent-job-json.OcFz3Y`.

**2026-11-21 — descubrir herramientas por la descripción de sus argumentos.**
Con Filesystem MCP 2.4.0 y Playwright MCP 0.0.86, las búsquedas `descend`
y `jpeg` dejaban al modelo únicamente con `search_tools`. Tras revisión
independiente, la capacidad consulta las descripciones de las propiedades
de primer nivel cuando tampoco coincide un nombre de argumento. En dos
runs locales la petición siguiente ofreció `directory_tree` y
`browser_take_screenshot`, respectivamente. En 1.003 consultas extraídas
de ambos catálogos, las 807 con resultados previos conservaron los nombres
y el orden. Las otras 196 dieron nuevas coincidencias. La muestra procede
del texto de los esquemas y no mide la relevancia para usuarios. Un agente
con el índice anterior pudo restaurar su búsqueda acortada por nombre de
argumento. Pasaron 258 pruebas offline, compilación estricta, formato y
ExDoc con enlaces. Evidencia en `/var/tmp/exagent-search-description.jAk4Lj`.

**2026-11-21 — nombres legibles tras finalizar un trabajo.** Un nombre con
un byte UTF-8 inválido permitía ejecutar el trabajo y conservarlo como
`:succeeded`, aunque el aviso al Server devolvía `:invalid_prompt` y leer
`job_status` fallaba con `:invalid_tool_result`. Tras revisión independiente,
la llamada directa rechaza el nombre antes de enviar y los dos constructores
de herramientas lo rechazan antes de devolver el callback. La sonda observó
cero trabajos y cero efectos al rechazarlo. Con `informe-ñ` y el nombre
vacío, las notificaciones llegaron y el modelo leyó el estado por su ID.
El cambio actúa en los llamadores actualizados. Pasaron 109 pruebas offline,
incluida la del agente de fondo con continuación, formato y ExDoc con enlaces.
Evidencia en `/var/tmp/exagent-job-label.aT5vqg`.

**2026-11-21 — resultados de herramienta que caben en el límite de salida.**
El hook de `OutputLimit` recorría el UTF-8 de un binario incluso cuando iba
a devolverlo íntegro. Tras revisión independiente comprueba primero su tamaño.
Con 32 KiB justo en el límite, la mediana local por llamada en OTP 29 pasó
de 32.785 a 13 reducciones para ASCII y de 8.209 a 13 para emojis. Son
mediciones del hook. Un run con dos herramientas entregó los 256 bytes
exactos de una y una vista de 254 bytes de la otra, cuyo resultado original
de 257 bytes llegó una sola vez a `on_truncate`. Coincidieron los contenidos
y el número de callbacks en 1.020 comparaciones, incluidas pistas inválidas.
Pasaron 187 pruebas offline, formato y ExDoc con enlaces. Datos en
`/var/tmp/exagent-output-scan.VnRthm`.

**2026-11-21 — coste de recuperar herramientas ya descubiertas.**
Con 2.000 herramientas y 250 cargadas desde el historial, la mediana local
de `Search.before_model_request/2` pasó de 5.079 a 259 µs en 17 muestras,
y de 1.428.000 a 23.032 reducciones en la muestra mediana. Con 500 ya
ofrecidas en un turno posterior, pasó de 1.636 a 638 µs. Se mide la
preparación de la oferta en OTP 29, sin latencia de proveedor.

Tras revisión independiente se adoptó un recorrido por los nombres pendientes.
En un run con 1.000 herramientas, cinco búsquedas y una restauración desde
JSON, las siete ofertas conservaron las mismas definiciones y su orden.
También coincidieron 1.000 combinaciones de ofertas e inventarios. Pasaron
98 pruebas offline, formato y ExDoc con enlaces. Datos y sondas en
`/var/tmp/exagent-search-loaded.QE4n0Z`.

**2026-11-21 — límite explícito en Tool.Search.** Con seis coincidencias,
`max_result: 1` y la concatenación de `[max_results: 5]` con
`[max_results: 1]` ofrecían cinco herramientas diferidas en la siguiente
petición. Tras la revisión independiente, el constructor rechaza las claves
desconocidas y repetidas con `ArgumentError` antes de crear la capacidad.
Con `Keyword.merge/2` el modelo recibió una herramienta diferida y con el
valor predeterminado recibió cinco, en el orden del catálogo. Pasaron 65
pruebas offline de búsqueda, herramientas, límites de salida y compactación,
el formato y ExDoc con enlaces. Sonda en
`/var/tmp/exagent-search-config.yZ3YAi`.

**2026-11-21 — verificación integrada de streaming, PubSub, esperas y MCP.**
La sonda aislada del procesador de OpenTelemetry falló al cerrar porque
compilaba el procesador sin `ExAgent.CallTimeout`. El montaje OTLP/gRPC
falló por la misma dependencia durante la compilación estricta. Tras revisión
independiente, ambos cargan la fuente del helper junto con la del procesador.
La sonda gRPC con receptor local pasó seis escenarios y tres ciclos de cierre
usando la revisión oficial fijada. Su informe registra los hashes de ambas
fuentes.

En Elixir 1.20.0/OTP 29, `bin/check --partitions 9` pasó las nueve fases.
Hubo 2.811 pruebas offline aprobadas, 33 excluidas y 241 s de suite
particionada. Los 212 archivos del TAR `a2104a2c6254` coincidieron por
SHA-256 con la captura probada, incluidos los 121 de `lib/`. En dos
consumidores de ese TAR en Elixir 1.18.4/OTP 28.1 se verificó la procedencia
de los 162 módulos. Pasaron 186 pruebas con el perfil mínimo y 19 con el SDK
de OpenTelemetry. La compilación de la dependencia `toml` emitió 15 avisos
de charlists en cada consumidor. Recibos en
`.exagent-local/checks/20261121T224341Z-1947556` y
`/var/tmp/exagent-crosscheck.ub9pvx`.

**2026-11-21 — catálogo MCP de una sola sesión.** Con dos servidores HTTP
locales, cambiar la resolución del nombre entre páginas devolvió
`first-a1, last-b1`. Reconectar el mismo cliente después de un 404 devolvió
`first-a1, last-a2`. Tras la revisión independiente, cada cursor lleva el
PID y la generación para su comprobación antes del siguiente envío. Ambos
casos devolvieron `:session_invalidated` con cero solicitudes de la segunda
página. Al volver a llamar a `tools/1` se obtuvo el catálogo completo del
cliente actual. Una sesión estable conservó sus dos páginas en orden. Pasaron
156 pruebas offline, formato y ExDoc con enlaces. Sonda y registros en
`/var/tmp/exagent-mcp-catalog.ARFBfr`.

**2026-11-21 — plazos de MCP válidos hasta el cierre.** Antes del cambio,
stdio envió `initialize` con un plazo excesivo y sólo pudo arrancar si la
respuesta ya estaba en el buzón. En HTTP se abrió una sesión cuyo cierre
falló antes de enviar `DELETE`. Tras la revisión independiente, el cliente
valida `:timeout` y el `:control_timeout` de HTTP al arrancar. Con el máximo
de 4.294.967.295 ms se completaron los dos handshakes y se observó el
`DELETE` en el servidor HTTP local. Con el máximo más uno, los dos transportes
rechazaron el inicio con cero envíos. Pasaron 187 pruebas offline y ExDoc
con enlaces. Sonda y resultados en `/var/tmp/exagent-mcp-wait.qGgTp9`.

**2026-11-21 — validar la espera antes de enviar chat o cierre.** Con una
espera de 4.294.967.296 ms, el chat ya estaba en el buzón del Server cuando
OTP lanzó `:timeout_value`. Hubo un despacho y llegó una respuesta tardía.
El mismo valor detuvo un procesador de exportación con un span pendiente.
Ambas APIs rechazan ahora esa espera con `ArgumentError` antes de enviar.
La sonda encontró cero peticiones, monitores y respuestas tardías del chat
con el valor inválido. El procesador siguió listo con su span. Un chat con
espera cero pudo ejecutarse después de devolver `:result_unconfirmed`.
Pasaron 93 pruebas offline, formato y ExDoc con enlaces. La sonda de chat
también pasó desde el TAR local en Elixir 1.18.4/OTP 28.1. Evidencia en
`/var/tmp/exagent-server-wait.ynXf0V`.

**2026-11-21 — confirmación del alta y la baja en PubSub.** Con el registro
ausente, Local y Phoenix.PubSub 2.3.0 lanzaban `ArgumentError` al proceso
suscriptor. Ahora los wrappers devuelven un error de suscripción no
confirmada para la operación. Un adaptador registró el alta y salió antes
del acuse. El suscriptor recibió exactamente un evento. El adaptador retiró
la suscripción y devolvió un valor inválido. La siguiente emisión entregó
cero eventos. La receta con Server ejecutó una petición con alta confirmada
y ninguna más al rechazar la suscripción. Pasaron 53 pruebas offline de
PubSub, Server y Session, formato y ExDoc con enlaces. Sondas y mediciones
en `/var/tmp/exagent-subscription.YtKF2w`.

**2026-11-21 — cierre del stream al entregar su terminal.** Un consumidor
vivo suspendió 64 enumeraciones al recibir el resultado final. Conservaba
64 guardianes y 64 monitores hasta la siguiente instrucción del propietario.
Con el cierre en la entrega del terminal quedaron cero de ambos y se
mantuvieron las 64 peticiones al modelo. La regresión también cubre el
terminal de error tras morir el worker y las dos instrucciones del
propietario tras un resultado. Pasaron 148 pruebas offline de streaming,
ReqLLM por TCP local y continuaciones, formato y ExDoc con enlaces.
Sonda y mediciones en `/var/tmp/exagent-terminal-stream.EStQY7`.

**2026-11-21 — verificación integrada de Store, Jobs y telemetría.** En
Elixir 1.20.0/OTP 29 pasaron 2.804 pruebas offline en nueve particiones,
con 33 exclusiones y 241 s en la fase particionada. Pasaron también la
compilación estricta, las sondas, ExDoc con enlaces y el aislamiento del
paquete. Los 211 archivos del TAR local `1d2957aa812b`, incluidos los
120 de `lib/`, coincidieron por SHA-256 con la captura de la suite.

Un consumidor temporal en Elixir 1.18.4/OTP 28.1 compiló los 161 módulos
desde ese TAR con el lock del checkout y dependencias locales. Pasaron los
ocho casos del manifiesto del perfil sin OpenTelemetry. El colector JSON
emparejó los dos intentos concurrentes, el evento de Jobs cubrió el plazo de
250 ms y el gestor conservó los 16 nombres de trabajo sin retener los
binarios originales de 1 MiB. Recibos de la suite en
`.exagent-local/checks/20261121T221052Z-1806746` y del consumidor en
`/var/tmp/exagent-integrated.cq2Shq`.

**2026-11-21 — correlación por intento en la telemetría del host.** Dos
llamadas concurrentes con agente, prompt e ID lógico idénticos terminaron
en orden inverso, una con error. El colector en ETS registró una colisión
y un terminal sin inicio. El campo `telemetry_span_context` permitió
emparejar ambos terminales, también tras convertir los metadatos a JSON.
Las pruebas verificaron en ejecución directa, stream y Server que la pausa
y la reanudación comparten ID lógico y emiten contextos distintos. Pasaron
71 pruebas offline, formato y ExDoc con enlaces. Evidencia en
`/var/tmp/exagent-attempt-correlation.vgjKcx`.

**2026-11-21 — confirmación del borrado de una continuación.** Un
adaptador de prueba sobre ETS persistió un recibo con el digest y la
revisión del borrado y dejó la fila legible en la revisión 3. La poda
aceptaba el resultado tanto con `replayed: false` como con `true`.
Ahora informa de `:invalid_store_return` para esa fila en ambos casos.
El Store ETS del paquete eliminó la fila de control y la siguiente lectura
devolvió `:not_found`. Pasaron 108 pruebas offline de Store y continuaciones,
formato y ExDoc con sus enlaces. Sonda y mediciones en
`/var/tmp/exagent-delete-ack.ErR5jo`.

**2026-11-21 — cierre del intento al pausar por aprobación.** En la sonda
con ETS, la ejecución directa, el stream y el Server emitían dos inicios y
un cierre durante un ciclo de pausa y reanudación. Las tres vías emiten
ahora un cierre `:paused` con tres tokens de entrada y otro `:succeeded`
con seis acumulados. Al fallar el guardado de la pausa, el único terminal
fue `:exception`. Las tres regresiones de pausa fallaron antes de aplicar
el cambio. Pasaron 111 pruebas offline de continuación, Server y
observabilidad, formato y ExDoc con enlaces. Sonda y mediciones en
`/var/tmp/exagent-pause-telemetry.iJrRxW`.

**2026-11-21 — relojes de telemetría del run y de Jobs.** La fecha del
evento de inicio pasó de 1951 al intervalo UTC observado por el llamador.
En Jobs, una tarea venció mientras se ejecutaba el handler de inicio. El
evento de fin pasó de medir 21 µs a medir 250.955 µs, incluidos los
250.914 µs del handler. La sonda también comprobó que el registro y el
evento fechan la admisión antes de la espera en el supervisor. Las dos
regresiones fallaron antes del cambio y pasaron con él. Pasaron 92 pruebas
offline de Jobs, Server y observabilidad, formato y ExDoc con sus enlaces.
Mediciones en `/var/tmp/exagent-telemetry-clock.I3p8P2`.

**2026-11-21 — retención de nombres dinámicos en Jobs.** Dieciséis trabajos
con nombres de 200 bytes mantenían en el gestor dieciséis binarios de 1 MiB
después de terminar el proceso emisor y recoger la basura. Con la copia
al admitir el trabajo, el gestor conservó los dieciséis resultados y cero
binarios de 1 MiB. La regresión comprueba los bytes y el tamaño referenciado
en `start/4`, `wait/3` y `status/2`, tanto en éxito como en fallo.
Pasaron 71 pruebas offline, formato, ExDoc y los enlaces del sitio generado.
Sonda y mediciones en `/var/tmp/exagent-job-name.ipRQ25`.

**2026-11-21 — revisión del recibo antes de despachar.**
Un adaptador de prueba devolvió el recibo de una intención de modelo
en la revisión 3 junto con el registro de la revisión 4, cuando la
cancelación ya había dejado el efecto incierto. Se observó un despacho.
Ahora el run devuelve un error de checkpoint con `:invalid_store_return`
y cero despachos. El reintento exacto del checkpoint recuperó el recibo de
la revisión 3 y el registro de la 4. El control sin cancelación completó
con una petición. Pasaron 220 pruebas focales y, tras exigir la revisión
entera exacta, 91 pruebas de Store y continuación, ExDoc y sus enlaces.
Sondas en `/var/tmp/exagent-store-ack.vnuCwb`.

**2026-11-21 — verificación integrada hasta la lectura de JSON de continuaciones.**
Pasaron las nueve particiones de `bin/check` con 2.800 pruebas offline,
33 exclusiones y 241 s en la fase particionada. Pasaron la compilación,
el harness, ExDoc, sus enlaces, la construcción y el aislamiento del TAR.
Los 211 archivos del paquete, incluidos los 120 de `lib/`, coincidieron
por SHA-256 con las fuentes de la suite. La captura precede al cambio en
la revisión del recibo. Recibos en `.exagent-local/checks/20261121T214139Z-1681589`.

**2026-11-21 — una decodificación del JSON por registro de continuación.**
La lectura compartida por ETS y PostgreSQL clasifica la fila por la
presencia de `record_version` en el objeto raíz. El mismo árbol ordenado
permite detectar claves duplicadas antes de validar el registro. La traza
de `Store.load_record/3` en ETS contó una llamada a Jason sobre los bytes
completos de la fila, frente a dos antes del cambio.

Con 31 lecturas por bloque A/B/B/A, la mediana de un registro sintético
de 1 MB pasó de 13,87–14,00 a 12,76–12,97 ms. Para un snapshot clásico
de 1 MB, la clasificación desde esa API tardó alrededor de 1 ms en ambas
versiones. La comparación de carga y escaneo coincidió en 14 casos,
incluidas claves escapadas, duplicados y registros en el límite de 8 MiB.
La traza también confirmó que `Record.decode/2` rechaza directamente una
entrada superior al límite antes de llamar al parser. La lectura del Store
sigue clasificando las filas clásicas grandes.

Pasaron 202 pruebas focales offline, ExDoc estricto y sus enlaces.
Sondas en `/var/tmp/exagent-record-parse.LW3mWF`.

**2026-11-21 — segunda página con un cursor largo.**
El Store devolvía cursores que superaban su propio límite de entrada de
4.096 bytes. Se retiró ese tope para aceptar el binario completo que emite
el adaptador. En ETS se alcanzó el siguiente run con cursores de 4.096,
4.097 y 16.390 bytes tras borrar el snapshot clásico de la primera página.
Dos continuaciones con un namespace de 512 bytes también se paginaron con
su cursor de 4.146 bytes. La poda pudo borrar el registro terminal de la
segunda página. El fixture de PostgreSQL confirmó el parámetro SQL exacto.
Pasaron 77 pruebas focales offline, ExDoc estricto y sus enlaces.
Sondas en `/var/tmp/exagent-scan-cursor.jxhuSs`.

**2026-11-21 — páginas ETS compartidas entre namespaces.**
ETS comprueba el prefijo de la clave antes de leer la fila. Las claves
descartadas consumen su plaza en la página y las candidatas pasan por la
validación completa. En una página de 100 claves ajenas, la traza contó
100 llamadas a `:ets.lookup/2` antes y cero después. En la medición local
A/B/B/A las medianas pasaron de 154–160 a 12 µs con cero registros propios,
de 2,06–2,08 a 1,82 ms con diez y quedaron en torno a 16,3 ms con cien.
Las medidas corresponden a 21 lecturas por bloque sobre datos sintéticos.
[Recorrido de claves en ETS](https://www.erlang.org/doc/apps/stdlib/ets.html)

Pasaron 70 pruebas focales offline y coincidieron 50 comparaciones de páginas,
cursores y errores. Queda un caso anterior independiente del filtrado: un
snapshot clásico con ID de 4.097 bytes produjo un cursor de 4.103 bytes que
la siguiente página rechazó con `:invalid_scan`. Sondas y límites en
`/var/tmp/exagent-ets-page.OQgzb0`.

**2026-11-21 — colisión de recibos al podar un registro terminal.**
Una cancelación con ID `delete-2` impedía borrar el registro en la revisión
2. En ETS dos pasadas consecutivas devolvieron `:operation_conflict`.
La poda ahora escoge un ID libre en el registro leído. La prueba cubre dos
IDs consecutivos ocupados y la sonda alcanzó el límite de 1.024 recibos.
El corte exacto de antigüedad retuvo el registro. Un cambio concurrente
de revisión produjo `:conflict`, y ocupar el ID tras el escaneo produjo
`:operation_conflict`. En ambos casos el borrado esperó a otra pasada.
Pasaron 93 pruebas focales offline, ExDoc estricto y sus enlaces.
Evidencia en `/var/tmp/exagent-prune-receipt.lpaoky`.

**2026-11-21 — fallos del servidor TCP en las pruebas de ReqLLM sin razonamiento.**
Una petición de prueba con un cuerpo truncado hacía caer el servidor local,
pero la prueba de rechazo previo al envío pasaba. El servidor ahora está
enlazado al proceso del test y es dueño de su listener. La misma petición
truncada hizo fallar la prueba en la lectura del cuerpo. El cierre normal
dejó de producir las dos excepciones observadas en `accept/2`. El callback
de limpieza espera la terminación del servidor antes del siguiente test.
[Ciclo de vida de ExUnit](https://hexdocs.pm/ex_unit/ExUnit.Callbacks.html)

Pasaron las 18 pruebas del módulo con semilla 1 y las 54 de la ejecución
conjunta con streaming con semilla 37556. Comparación y fallo inyectado
en `/var/tmp/exagent-none-fixture.UslZAb`.

**2026-11-21 — reintentos disponibles en la consulta de ejecución.**
Con el modelo detenido dentro de una petición, `get/2` ofrecía un
reintento que el Store rechazaba con `:invalid_effect_retry`. Ahora la
consulta y la autorización exigen una ejecución incierta y, para modelos,
los datos guardados de la petición. En ETS el intento siguió visible como
activo, con cero reintentos ofrecidos. Tras recuperar el claim se ofreció
uno en la revisión recuperada y la reanudación completó con dos peticiones.
Un registro legible sin los datos de la petición ofreció cero reintentos.
Pasaron 54 pruebas focales offline, ExDoc estricto y sus enlaces.
Sondas en `/var/tmp/exagent-live-retry.gftLdy`. La suite focal registró
dos cierres de listener en el fixture de ReqLLMNoneTest durante la ejecución.

**2026-11-21 — verificación integrada hasta la reconciliación de intentos retirados.**
Pasaron 2.797 pruebas offline con 33 exclusiones en nueve particiones
(241 s), el harness, ExDoc, sus enlaces y la construcción del TAR.
La prueba de aislamiento agotó los inodos de `/tmp`. Se verificó el
checksum del mismo TAR y pasó esa fase con `TMPDIR` en `/var/tmp`.
El manifiesto de la suite cubre las fuentes previas al cambio de consulta.
Recibos en `.exagent-local/checks/20261121T211247Z-1561428`.

**2026-11-21 — reconciliación de intentos retirados.**
Después de autorizar un reintento de modelo, la respuesta tardía del
original podía avanzar la revisión y eliminar la incertidumbre histórica.
En ETS, tanto la API como el comando directo al Store rechazan ahora esa
evidencia con `:invalid_model_reconciliation`. Al reanudar, el reintento
usa su clave original y el resultado contabiliza dos peticiones y un
intento histórico incierto. El Store también rechaza con `:invalid_effect`
el recibo de una herramienta retirada cuando su sucesora sigue incierta.

La sonda de compatibilidad recuperó el recibo de una reconciliación antigua
ya aplicada. Ese registro requiere inspección del host antes de reanudar.
Pasaron 87 pruebas focales offline, ExDoc estricto y sus enlaces.
Evidencia en `/var/tmp/exagent-model-retired.at3Y6x`.

**2026-11-21 — autorización de la reconciliación de modelos.**
`Continuation.reconcile_model/5` comprueba la propuesta portable y pide
autorización antes de llamar al codec o al preflight. La sonda con ETS
confirmó que tanto la propuesta válida denegada como la de perfil inválido
denegada devuelven `:unauthorized` sin invocar esos callbacks ni cambiar la
revisión. Una propuesta autorizada con perfil inválido conserva el error
del perfil. Tras perder el acuse del Store, repetir la evidencia exacta
recuperó el recibo y cambiarla devolvió `:operation_conflict`. La ejecución
reanudada usó la respuesta reconciliada con una sola petición contabilizada.

Pasaron 87 pruebas focales offline, ExDoc estricto y sus enlaces.
Recibos A/B en `/var/tmp/exagent-reconcile-authorize.Wordt8`.

**2026-11-21 — estado de callbacks durables sin confirmar.**
Tras perder un acuse de selección, mezcla, preparación o wrapping,
las consultas mostraban `:claimed` y el filtro `:executing` omitía el
registro. `get/2` y `list_runs/2` ahora aplican la regla de recuperación
y muestran los cuatro casos como `:executing`. La sonda con ETS verificó
la revisión exacta durante las lecturas y obtuvo `:uncertain` tras
recuperar el lease vencido. Con la selección ya confirmada, la consulta
dio `:claimed` y la recuperación dio `:ready`. El ejemplo de despacho
de Jobs pidió recuperación después del vencimiento en los cinco casos.

Pasaron 174 pruebas focales offline, ExDoc estricto y sus enlaces.
Recibos A/B en `/var/tmp/exagent-unresolved-status.WzKTHx`.

**2026-11-21 — subtotal estimado antes de preparar un sucesor.**
Con un subtotal parcial de 5 céntimos y un tope de 5, Composition
invocaba el mapper y Flow el codec del sucesor antes de detener el
despacho. Ahora ambos frenan antes de prepararlo. En Composition el
error conserva `{:usage_limit_exceeded, :budget_cents, 5}` en fase
`:prepare`. Queda una sola petición y el registro contiene solo el
primer paso. La sonda de recuperación obtuvo el mismo rechazo con
topes de 4 y 5. Con 6 se completó el sucesor en las tres rutas con dos
peticiones, subtotal de 5 y coste total desconocido.

La preparación, la admisión del Scope y la validación de transiciones
usan la misma selección de coste. La contabilidad estricta sigue
requiriendo coste completo. Pasaron 177 pruebas focales offline,
ExDoc estricto y sus enlaces. Recibos A/B en
`/var/tmp/exagent-successor-subtotal.cAavtD`.

**2026-11-21 — recuperación entre pasos de Composition.**
El formato 10 daba `:unsupported_composition_boundary` ante un registro
listo antes del primer paso o entre pasos. Tras un fallo de escritura del
primer input y tras perder el acuse de `step_output`, las dos regresiones
recuperan el registro tras vencer el lease y completan A→B→C con un nuevo
intento. Conservan el ID, el prefijo confirmado, sus tres peticiones y el precio ya
registrado. La sonda con una delegación confirmó un único efecto y cuatro
peticiones previas. Al reanudar, solo se ejecutó el sucesor y el coste
pasó de 8 a 9 sin recargar la delegación.

La admisión requiere resultados disponibles para todos los nodos cerrados.
Un mapper cuyo input aún no se confirmó puede ejecutarse de nuevo. Pasaron
192 pruebas focales offline, ExDoc estricto y los enlaces. Comparación A/B en
`/var/tmp/exagent-composition-review.S0izva`.

**2026-11-21 — límites de modelo para Judge con continuación.**
En ETS, Judge podía revisar una salida tipada fuera del cupo y del plazo
del ejecutor. Ahora los límites de peticiones, tokens, coste o concurrencia
del run o sus ancestros bloquean la revisión separada, incluso con margen
y `on_error: :accept`. El error se detecta tras la petición del ejecutor.
Las sondas de run y Composition hicieron cero peticiones al revisor y
dejaron el registro reclamado sin resolución de salida. Tras vencer el
lease de un run sin límite de tiempo activo, el cupo persistido volvió a
bloquear la revisión al reanudar con una definición que lo omitía.

Sin esos límites, la revisión separada mantiene su tratamiento de los
fallos del proveedor y hereda el plazo del run, también al repetir por
formato de veredicto. Su uso sigue fuera de la contabilidad durable.
Pasaron 174 pruebas focales offline, ExDoc estricto y sus enlaces.
`bin/check --partitions 9` pasó con 2.793 pruebas, 33 exclusiones y 241 s
en la fase particionada. Pasaron el harness, la documentación y la
construcción y el aislamiento del paquete. Los recibos preceden a esta
entrada de roadmap y están en `.exagent-local/checks/20261121T171409Z-646634`.

**2026-11-21 — límites de modelo para Advisor con continuación.**
Con `request_limit: 1`, el modelo principal agotaba la plaza y el asesor
se despachaba, aunque el resultado solo contaba una petición. Con margen
también faltaba la admisión. Advisor ahora omite la consulta separada si
el run o un ancestro limita peticiones, tokens, coste o concurrencia.
Tras aprobar y reanudar con una definición más laxa, la sonda y la regresión
conservaron el cupo registrado y dieron cero despachos del asesor. La
sonda de Composition comprobó el límite de la raíz. Las consultas con
solo un límite de herramientas siguieron aportando sus tokens y recibieron
el plazo del ámbito. Pasaron 126 pruebas focales offline, ExDoc estricto y
la comprobación de enlaces.

La admisión de Advisor dentro de un presupuesto durable queda pendiente.
Debe vincular la petición a una intención y recuperar su contabilidad
junto con la delegación. Hoy el host puede usar una delegación con
descriptor durable para consultar otro modelo bajo ese presupuesto.

**2026-11-21 — cancelación de Jobs sin acuse.**
Un intermediario aplicó la cancelación y salió antes de responder. La API
directa propagaba el exit y `cancel_job` decía que el almacén estaba
indisponible. La API distingue ahora `:result_unconfirmed` de la ausencia
observada (`:unavailable`). La herramienta conserva el ID y dirige al agente
a `job_status`. El trabajo real quedó detenido en las dos rutas y una
cancelación repetida devolvió el terminal retenido. Una sonda adicional
bloqueó la respuesta del almacén real durante cinco segundos y confirmó
la misma clasificación y recuperación mediante `status/2`.
Pasaron 104 pruebas focales offline, ExDoc estricto y sus enlaces.

**2026-11-21 — transcripción acotada de Judge, Advisor y Eval.**
Se mantiene el recorrido cronológico que empareja llamadas y resultados.
El texto se construye según la ventana de bytes. Con 100 resultados
estructurados que sumaban 4,7 MB de JSON, la mediana del render pasó de
37,24 a 0,72 ms con 1 KiB y de 38,37 a 2,13 ms con el límite por defecto
de Judge (24.000 B). Con 100 mapas breves que cabían pasó de 66,91 a
69,47 µs. Son medidas locales sobre datos sintéticos, con OTP 29, Elixir
1.20 y `+S 2:2`, en cuatro bloques A/B/B/A de una sola VM.

Las 6.644 comparaciones dieron los mismos bytes. Judge recibió el mismo
prompt con un historial de 5,9 MB admitido por la API pública. La regresión
fija los bytes del último mensaje de usuario, los huecos y un resultado
numerado cuando las entradas nuevas ya exceden el presupuesto. Pasaron
99 pruebas focales offline, ExDoc estricto y la comprobación de enlaces.

**2026-11-21 — fallo síncrono al pedir aprobación.**
`raise`, `throw` y `exit` producían `:unknown` con cero invocaciones y
ningún evento de inicio. Ahora la herramienta queda `:not_executed`, con
un aviso fijo en el historial y el motivo `:tool_approval_failed` para el
host. La regresión confirmó una petición y ausencia de efecto incierto.
La sonda de denegación explícita llegó al siguiente turno con `:denied`.
Pasaron 149 pruebas focales offline, ExDoc estricto y sus enlaces.

**2026-11-21 — gate integrado hasta los límites de Judge.**
`bin/check --partitions 9` pasó con 2.785 pruebas offline, 33 exclusiones
y 241 s de fase particionada. Pasaron el harness, ExDoc, sus enlaces y
la construcción y el aislamiento del paquete. El manifiesto cotejado
corresponde al checkout anterior al ajuste de aprobación. Recibos locales
en `.exagent-local/checks/20261121T163558Z-487238`.

**2026-11-21 — límites compartidos del revisor de salida.**
Con la política por defecto, Judge aceptaba un borrador tras siete rechazos
de contabilidad estricta o concurrencia en la sonda. Ahora el run falla con
el motivo exacto y conserva las peticiones ya admitidas. Dos rechazos de
contabilidad y la saturación de la plaza no despacharon al revisor. El
control de fallo ordinario del proveedor siguió la política `:on_error`.
Pasaron 170 pruebas focales offline, ExDoc estricto y sus enlaces.

**2026-11-21 — claves únicas en la salida JSON nativa.**
ReqLLM stock conservó los bytes de la respuesta sobre TCP local. El parser
anterior completó el run con un valor elegido entre claves repetidas. Ahora
los duplicados de raíz y anidados dan `uniqueKeys` en las tres APIs probadas.
Una corrección válida completó tras dos peticiones. La sonda de reconciliación
en ETS rechazó la respuesta ambigua y completó con la de claves únicas, sin
otra petición en ninguno de los dos casos. Pasaron 112 pruebas focales offline,
ExDoc estricto y la comprobación de enlaces.

**2026-11-21 — validación del éxito buffered en Fallback.**
Un candidato devolvió una llamada de herramienta con un mapa como estado.
La sonda registró un efecto y un segundo chat que falló con cero peticiones.
La revisión confirmó el mismo control de forma que ya aplica el core sin
grupo. Ahora el primer chat devuelve `:invalid_model_result` sin ejecutar
la herramienta ni cambiar de candidato, y el segundo completa con el primario.
La sonda confirmó el rechazo de ambos campos inválidos en grupos planos y
anidados, y que el marcador interno de preflight solo pasa entre grupos.
Pasaron 157 pruebas focales offline, incluidas las de continuación, además de
ExDoc estricto y la comprobación de enlaces.

**2026-11-21 — pruebas TCP de rechazo en streaming ReqLLM.**
Al cerrar el socket tras el POST y antes de responder, las dos pruebas
de sobres inválidos y finales incompletos daban verde. Con las nuevas
aserciones fallan ambas, y las 36 pruebas del módulo pasan offline con
las respuestas previstas. La revisión confirmó que ExUnit cierra el
proceso del test antes de `on_exit`. Al transferir el listener al
productor y esperar su salida en el desmontaje, los cinco `MatchError`
de la corrida base bajaron a cero con la misma semilla (`37556`). El
precedente de comprobar la causa del fallo en la API pública está en
[Jido Action](https://jido-action.hexdocs.pm/testing.html#testing-error-scenarios)
y [Temporal](https://docs.temporal.io/develop/go/best-practices/testing-suite).

**2026-11-21 — propiedad de una enumeración suspendida.**
Desde otro proceso, reanudar el stream adelantaba un fragmento al
buzón del dueño y dejaba esperando al llamante. Cerrar desde ese
proceso detenía la ejecución del dueño. Ahora ambas instrucciones
lanzan `ArgumentError` antes de enviar demanda o iniciar el cierre.
La sonda y la regresión confirmaron que el dueño todavía recibe el
resto en orden y un solo terminal. También se pudo crear un enumerable
en un proceso y empezarlo a recorrer en otro.

La revisión confirmó que ambos controles deben preceder a la demanda
y al finalizador. Pasaron 134 pruebas focales offline, incluidas las
de reanudación durable, además de ExDoc estricto y sus enlaces.

**2026-11-21 — capacidad de notificaciones de Jobs.**
Con `max_running: 1` y `max_finished: 1`, la misma sonda pasó de seis
callbacks bloqueados con 300.000 bytes de resultados a un callback con
50.000 bytes y cinco rechazos `:busy`. La regresión comprueba que el
rechazo no arranca el trabajo, que el FIFO puede expulsar el resultado
sin liberar el aviso y que la salida del callback abre otra plaza.
Un trabajo sin aviso completa mientras esa plaza está ocupada. La
sonda con dos plazas comprobó la cuenta conjunta de un trabajo en
curso con aviso y un callback bloqueado, incluida la liberación tras
la caída del callback.

La revisión eligió derivar las reservas de los trabajos activos y
monitorizar solo los callbacks ya lanzados. Pasaron 91 pruebas focales.
`bin/check --partitions 9` pasó con 2.783 pruebas offline, 33 exclusiones
y 241 s de fase particionada. También pasaron el harness, ExDoc, los
enlaces, la construcción y el aislamiento local del paquete. Las
fuentes verificadas incluyen los cambios de progreso, Session y plazos
de Jobs. El resultado mide el gate local particionado.

**2026-11-21 — plazo de Jobs independiente del gestor.**
En la sonda de 300 ms, el trabajo seguía vivo a los 600 ms y pudo
producir un efecto antes de que el gestor publicara `:succeeded`.
Con el vigilante, la tarea salió mientras el gestor seguía suspendido
y el estado final fue `:timeout`. También salió mientras un handler
de telemetría síncrono retenía el gestor.

La revisión eligió conservar cualquier resultado ya enviado y marcar
solo la salida causada por el plazo. La regresión incluye resultado
temprano, caída externa y cancelación encolada durante la expiración.
La sonda observó la salida de tarea y vigilante tras finalizar, cancelar
o perder al gestor, y comprobó los plazos mínimo y máximo. Pasaron 167
pruebas focales offline, ExDoc estricto y sus enlaces. La publicación
de estados sigue dependiendo del gestor.

**2026-11-21 — admisión de participantes en Session con Store.**
Con ETS, un ID compuesto o un binario inválido dejaban el roster
en la revisión 2 sin confirmar. Reintentar el checkpoint seguía
fallando y el turno quedaba bloqueado hasta restaurar la revisión 1.
Ahora se rechazan esos IDs al arrancar o al incorporar al participante.
La regresión conserva la revisión y el roster tras el rechazo, incorpora
un ID UTF-8 válido y verifica el turno y el ID entero tras reiniciar.
Un ID compuesto sigue siendo válido en una sesión sin Store.

La revisión previa mantuvo el alcance en la admisión del roster y el
formato existente del snapshot. La sonda pública confirmó ambos rechazos
y el siguiente turno. Pasaron 98 pruebas focales offline, ExDoc estricto
y sus enlaces.

**2026-11-21 — progreso de herramientas con el hook terminado.**
Con una herramienta todavía bloqueada, Server guardaba los 8.197
bytes del resultado anterior a `Tool.OutputLimit` aunque la otra
tarea ya había terminado. Con la actualización de progreso por
tarea, el aborto, la restauración ETS y la siguiente petición
conservaron los mismos 256 bytes. La regresión observa el resultado
original durante el hook y el recortado mientras la otra tarea sigue
en curso. El historial final conserva el orden de las llamadas.

La revisión eligió recibir las tareas terminadas desde el productor
del lote. Los plazos por tarea, los grupos exclusivos y el cierre
durable pasaron en 319 pruebas focales offline. Pasaron ExDoc estricto
y los enlaces. En las dos sondas locales con 16 retornos recortados
y callback, la mediana pasó de unos 1,47 ms a 1,62–1,79 ms por run.
Las muestras adicionales se publican cuando cambia el resultado
observado. En continuaciones, sigue rigiendo la evidencia del escritor.

**2026-11-21 — preparación de los bordes del Writer de secuencia.**
Las pruebas de entrada y salida toman el tamaño del token del primer
intento con margen. Eso evita 38 arranques del Writer por semilla.
Cada fila sigue probando el límite exacto, un byte por debajo y uno
por encima a través de Composition y ETS. La fila del intento de
modelo usa la búsqueda independiente porque su límite incluye una
proyección mayor. En esa fila, el diagnóstico emitido con 80.000
bytes daba un umbral un byte inferior al observado.

En dos semillas con Elixir 1.20.0 y OTP 29, las tres filas pasaron de
5,0 a 2,9 s a `+S 2:2`. En Elixir 1.18.4 y OTP 28 pasaron de 4,8 a
2,8 s. Los 12 casos completos pasaron en OTP 29 y produjeron las
mismas 18 observaciones de tamaño, CAS y token que la suite integrada.
La preparación más corta conserva el nivel de integración. Jido
distingue las pruebas del AgentServer de las pruebas de comandos puros.
Temporal también distingue los niveles y recomienda concentrar las
pruebas en integración.
[Pruebas en Jido](https://jido.hexdocs.pm/testing.html)
[Pruebas de integración en Temporal](https://docs.temporal.io/develop/go/best-practices/testing-suite)

**2026-11-21 — verificación integrada de streaming, Server y Flow.**
`bin/check --partitions 9` con Elixir 1.20.0, OTP 29 y `+S 2:2`
completó 2.780 pruebas offline y 33 exclusiones en 240 s de fase
particionada. Pasaron también el formato, el harness, ExDoc, los
enlaces, la construcción y el aislamiento del paquete local. La
captura de fuentes incluye la optimización del stream directo, la
cancelación de Server y la concesión de la VM de Flow.

En la partición 4, un observador externo leyó el registro al salir
la VM de Flow con la caída esperada. La revisión 70 conservaba el
fallo `call` y dejaba 7.638 ms de la concesión de 12.000 ms. La
recuperación completó el Flow sin repetir efectos. Se conserva la
concesión de 12 s.

**2026-11-21 — medición del tamaño JSON con iodata.**
Se midió devolver iodata desde la validación de `Record` y convertirla
a binario solo en `encode/2`. Se conservaron los bytes de salida, el
readback y el rechazo por capacidad. En seis muestras por variante
con `+S 2:2`, validar un registro de casi 8 MiB pasó de 49,8 a 49,5 ms.
Leer el registro con escapes pasó de 141,9 a 146,0 ms. Se aplaza el
cambio por falta de ahorro de tiempo medible. La sonda midió latencia.

**2026-11-21 — cancelación de un Server con un modelo que atrapa salidas.**
La sonda con dos Server reprodujo `:result_unconfirmed` a los 5.001 ms
y un chat independiente bloqueado durante 5.014 ms. Con terminación
directa en el supervisor compartido, la misma sonda recibió `:ok` en
3 ms y el chat independiente terminó en 5 ms. Se conservan un solo
evento correlacionado, la terminación del proceso directo y el
siguiente turno. La revisión eligió el mecanismo síncrono de OTP.

La regresión confirma ausencia de la señal `:shutdown` al modelo, el
motivo `:aborted` en el chat y un evento terminal. Pasaron 162 pruebas
focales offline, incluidos el cierre durable y el transporte ReqLLM
local. Pasaron ExDoc estricto y sus enlaces. La espera del proceso
directo sigue sujeta a llamadas nativas no interrumpibles.

**2026-11-21 — coste del streaming directo sin callback de progreso.**
`ExAgent.run/3` con `:stream_text` conserva sus fragmentos hasta que
se necesita la respuesta provisional. Sigue leyendo el ledger en cada
fragmento. Con 2.048 fragmentos sintéticos de 384 bytes y `+S 2:2`,
seis muestras por variante en orden A/B/B/A dieron medianas de 38,6 y
11,6 ms. Con 128 fragmentos dieron 1,39 y 1,01 ms. Los tiempos de
`run_stream/3` y del control con callback se solapan. Ese contrato de
snapshots completos sigue teniendo el coste de concatenar los prefijos.

La revisión previa confirmó la equivalencia de la lectura del ledger.
La regresión pública comprobó texto, razonamiento, uso y subtotal al
fallar con y sin callback. En la sonda que detuvo el ledger tras el
delta, el error conservó los tokens y el subtotal de 5 céntimos.
Pasaron 163 pruebas focales offline, ExDoc estricto y sus enlaces.

**2026-11-21 — concesión de la VM que falla en la recuperación de Flow.**
La VM del caso A8 que cae antes del wrapper usa 12 s de concesión. El
arranque y la VM de recuperación siguen usando 20 s. Se conserva la salida
71, la espera hasta el vencimiento real, el registro `ready` y una sola
ejecución de cada efecto. El fixture necesita esa expiración real para
probar el relevo entre VMs. Temporal separa las pruebas con avance de reloj
del replay de historial. [Pruebas y replay en Temporal](https://docs.temporal.io/develop/go/best-practices/testing-suite)

En las sondas focales a `+S 2:2`, el caso pasó de 31,2 a 22,4–22,5 s
con 12 s en dos semillas y dejó un mínimo de 7,6 s de concesión tras
la caída. Se prefirió 12 a 8 s porque la concesión también acota el
plazo efectivo del intento. Pasaron los 16 casos de `FlowRuntimeTest`.
La medición integrada posterior dejó un margen de 7.638 ms.

**2026-11-21 — preparación del límite de recibos para aprobaciones.**
Cuatro sondas de los 990 checkpoints por el Journal o por ETS directo
conservaron los 1.007 recibos del prefijo, los bordes de 1.008 y 1.009
con reserva de 15 y el rechazo `:receipt_limit`. La media de pared pasó
de 32,4 a 32,3 s y el pico de memoria fue parecido. Se conserva el fixture.

**2026-11-21 — privacidad de diagnósticos nativos de ReqLLM.**
Con ReqLLM 1.31.0, los HTTP 400 y 429 de un servidor TCP local dejaron
cuerpo y cabeceras en Logger y en `metadata.error` del evento nativo,
aunque ExAgent excluía esos datos y `payloads: :none` omitía los payloads.
El nivel por módulo y el filtro limitado al handler de exportación
suprimieron los avisos del proveedor con un solo POST por caso. Se
conservaron el estado HTTP, `Retry-After` y los avisos de la aplicación.
El filtro dejó visible el aviso para otros destinos. La revisión acotó
la solución a opciones del host documentadas en la guía de observabilidad.
Pasaron 84 pruebas focales offline y la sonda de seis casos.
En `bin/check --partitions 9` pasaron 2.779 pruebas con 33 exclusiones
en 245 s. Tras corregir un autoenlace al módulo interno en la guía,
pasaron ExDoc estricto, sus enlaces, la construcción y el aislamiento del
paquete al repetir esas etapas. La captura de la suite coincide en código
y pruebas con el árbol final.

**2026-11-21 — estado del modelo al fallar un adaptador.**
Dos chats públicos reprodujeron que un `RequestError` 503 con un mapa en
`model` bloqueaba el segundo turno, y que un mapa en `partial_response`
hacía perder el 503, el cursor válido y el texto provisional del stream.
La revisión previa aceptó descartar ambas formas en el núcleo. En buffered
y streaming, el run conserva el 503 y `retry_after_ms: 125`, y el siguiente
chat usa el cursor anterior o el actualizado, según la evidencia recibida.
El control con una muestra válida conserva su texto y tres tokens de entrada.
Pasaron 151 pruebas focales offline, ExDoc estricto y enlaces.

**2026-11-21 — presupuesto antes del despacho de una petición reservada.**
Un hijo detenido tras la admisión todavía despachaba aunque su hermano
hubiera elevado el uso compartido de 1 a 9 tokens con límite de 8.
La revisión previa aceptó reutilizar el control del scope con el uso
de la propia petición excluido. La regresión pública conserva las tres
admisiones, bloquea ese despacho y deja 9 tokens contabilizados. Con
límite 12 el último despacho termina con 11. Las sondas comprobaron
también el límite exacto de 9 y el rechazo por subtotal de 9 céntimos.
Pasaron 219 pruebas focales offline de contabilidad, core, continuidad y
composición, además de ExDoc estricto y la validación de enlaces.

**2026-11-21 — subtotal de uso al fallar un stream.**
En una ejecución con dos hijos y un límite compartido de 10 céntimos,
cerrar el primer stream volvía a valorar el informe anterior. Una
tarifa que cambiaba de 11 céntimos a cero permitía el segundo
despacho. Un error genérico, un RequestError sin muestra y un EOF
ahora conservan 11 céntimos con cobertura parcial y el segundo hijo
queda bloqueado antes de I/O. Un RequestError con cifras nuevas
actualiza el subtotal a 13 en la sonda. Pasaron 170 pruebas focales
offline, incluido el control de contabilidad en el ancestro.
`bin/check --partitions 9` verificó también el preflight anidado y el
ajuste de memoria de la suite. Las nueve particiones sumaron 2.777
pruebas aprobadas y 33 exclusiones en 241 s. Pasaron ExDoc, la
comprobación de enlaces, la construcción y el aislamiento del paquete.

**2026-11-21 — preflight terminal de Fallback anidado.**
Tras el 503 de un candidato, el grupo exterior usaba su respaldo si
el siguiente candidato rechazaba el preflight con otro 503. Ahora
el rechazo conserva la condición terminal al cruzar el grupo. En
buffered y streaming, el caso directo devuelve el motivo original
y el estado actualizado del único candidato despachado. En la sonda
durable, ETS conserva el intento en `claimed`, con una admisión,
un despacho y cero herramientas. El control de un 503 de proveedor
sigue alcanzando el respaldo. Pasaron 103 pruebas focales offline,
ExDoc estricto y la comprobación de enlaces.

**2026-11-21 — memoria del test de capacidad de un paso activo.**
Las pruebas de capacidad pasan por `Store.transition/5` sobre la misma
tabla ETS. El adaptador de fallos sigue preparando el intento y los CAS
medidos evitan sus notificaciones sin consumidor. La sonda emparejada
del horizonte pasó de 1.990 mensajes pendientes a cero, de 1,44 GiB a
399 MiB de RSS máximo y de 55,6 a 39,6 s de ExUnit. El borde de recibos
sigue en 1.017 más 7 reservados. Los bordes de bytes, el replay y la
reserva de limpieza se verifican sobre el mismo CAS real. La octava
partición, repetida después del gate completo, conservó los límites
exactos y los estados de sus 284 casos (283 aprobados y uno excluido).

**2026-11-21 — concurrencia de restauración y aprobación en la suite.**
Seis módulos pasan a `async: true`. Sus tablas ETS, procesos y archivos
temporales son propios y los casos dentro de cada módulo siguen en serie.
La preparación de salidas con dos o más pasos previos usa 1,5 s de
concesión. Los prefijos más cortos usan 1 s. Con `+S 2:2` y semilla 37556,
las comparaciones emparejadas bajaron de 322,7 a 157,3 s de pared en la
partición 3 y de 315,2 a 238,5 s en la 9. Se conservaron los 235 y 460
casos y sus estados. El pico RSS pasó de 367 a 392 MiB y de 605 a
557 MiB, respectivamente. En la medición emparejada, el peor tiempo de
preparación fue 417 ms con historial largo y 150 ms con el corto.
La sonda con otra semilla, anterior al ajuste de la concesión larga,
conservó la identidad y el estado de los 2.807 casos registrados en
las nueve VMs. Con las concesiones finales, la fase de pruebas de
`bin/check --partitions 9` bajó de 314 a 256 s. Pasaron las 2.774 pruebas offline,
con 33 exclusiones, y también el harness, ExDoc y el paquete local.

**2026-11-21 — concesión de preparación en la matriz de restauración de herramientas.**
La captura del fixture histórico usa una concesión de 1 s y devuelve la
configuración de 2 s para la reanudación. La guarda de preparación exige
que la concesión siga vigente al releer el registro. La recuperación
sigue esperando el vencimiento real y pasando por el CAS de ETS.
Con Elixir 1.20.0, OTP 29, `+S 2:2` y semilla 37556, los 99 casos
conservaron identidad y estado. Su tiempo acumulado pasó de 202,9 s en
la referencia focal a 114,3 s en la pasada de nueve VMs. El remanente
mínimo de las 98 capturas instrumentadas fue 722 ms. La cuarta
partición completó su fase ExUnit en 210,5 s frente a los 297,2 s del
gate anterior. Las nueve particiones offline sumaron 2.774 pruebas
aprobadas y 33 exclusiones. El tiempo total depende de la partición
más lenta.

**2026-11-21 — proyección de errores JSON-RPC en herramientas MCP stdio.**
Un error válido introducía `message`, `data` y otros campos en la causa
del run, su historial y el registro ETS. Ahora la herramienta descubierta
conserva `{:jsonrpc_error, code}` en esos límites, como en HTTP. El
resultado es `:failed` con una sola petición al modelo. El retorno
directo ofrece el mapa completo para diagnóstico del host. Las sondas
con el transporte inyectado y con un Port real comprobaron la misma
proyección y el mapa directo. Pasaron 152 pruebas MCP offline, ExDoc
estricto y su validación de enlaces.

**2026-11-21 — pérdida del proceso Client durante una llamada MCP.**
Tras recibir un POST, la muerte del cliente propagaba al llamante
un exit con los argumentos de la herramienta. La misma causa llegaba
a `RunError.reason` de la ejecución durable. Ahora el llamante recibe
`:result_unconfirmed` y el registro queda `:uncertain` con un solo
efecto. Un PID local comprobado como muerto antes del envío devuelve
`:client_not_running`. La sonda distingue esa ausencia de un exit
`:noproc` provocado después del POST, que sigue siendo incierto.
Pasaron las 152 pruebas MCP offline y cuatro casos de sonda. El test
de socket conservó los controles de limpieza y el conteo de POST.

**2026-11-21 — gate integrado hasta los errores HTTP de gateway.**
`bin/check --partitions 9` offline con `+S 2:2` pasó los nueve gates.
ExUnit completó 2.774 pruebas y excluyó 33 en 314 s de pared. Los
691 archivos coincidieron con el manifiesto de la captura. ExDoc,
enlaces, empaquetado local y aislamiento del paquete pasaron. La
captura precede al cambio de retorno de `Client.call_tool/3`, cubierto
por las focales de la entrada anterior. La ejecución en serie sigue
siendo la referencia de release.

**2026-11-21 — pérdida de resultado MCP con un error HTTP final.**
Con Finch, loopback y ETS, el 500 del origen y los 502, 503, 504, 520
y 524 de un gateway de prueba dejaban un efecto registrado como
`:failed`. Ahora los seis dejan `:unknown` y `:uncertain`, con una
petición de modelo. Las llamadas directas y el listado entregan el
código HTTP. Los controles 501 y 522 conservan el fallo confirmado.
En la sonda 504, un recibo del origen permitió reconciliar y completar
el segundo turno de modelo con un único POST de herramienta. El cuerpo
del error quedó fuera del diagnóstico y del registro. Pasaron 152
pruebas MCP offline, siete casos de sonda y ExDoc estricto con enlaces.
Las pruebas usan un gateway local. La comparación con Envoy, el SDK de
MCP y Cloudflare se hizo sobre su código o documentación.

**2026-11-21 — respuesta MCP perdida antes del status HTTP final.**
Un POST completo seguido de EOF quedaba `:failed` con el mismo error
que una conexión rechazada. Con Finch 0.24 y ETS, el callback de envío
deja ahora el primer caso `:unknown` y el registro `:uncertain`, con un
efecto y una petición de modelo. La conexión rechazada antes de escribir
el cuerpo conserva el fallo confirmado. La sonda cubrió también EOF y
exceso de cabeceras tras 103, las llamadas directas y la longitud del
cuerpo. Pasaron 144 pruebas MCP offline y ExDoc estricto con enlaces.

Con HTTP/1.1, TCP reutilizado y RTT emulado de 30 ms, 50 muestras por
variante dieron medianas de 30,61 y 30,59 ms antes y después con el
`TCP_NODELAY` que Finch activa por defecto. Al desactivarlo en el cliente,
las medianas fueron 30,66 y 101,15 ms con ACK retardado. La guía documenta
esa opción, las conexiones reutilizadas que cierran durante checkout y
el requisito de HTTP/1.1. Las excepciones sin acumulador devuelto por
Finch siguen pendientes de evaluación.

**2026-11-21 — respuesta final MCP tras HTTP 100 y 103.**
Finch y Mint entregaban primero el 100 y ExAgent cerraba la petición.
El registro ETS quedaba en `:claimed` con el efecto `:failed`, aunque
el servidor enviaba un 200 válido. Ahora la misma llamada completa con
un solo efecto `:succeeded` y dos peticiones al modelo. Solo las
cabeceras finales seleccionan sesión y contenido. El presupuesto suma
los nombres y valores más tres bytes por estado interino. Al quitar
ese cargo en una copia, se aceptó un byte por encima del límite.
La sonda verificó inicialización, acuses, DELETE, rechazo final, 101, EOF y
41 bloques vacíos bajo un presupuesto de 120 bytes. Pasaron 142 pruebas
MCP offline, ExDoc estricto y la validación de enlaces. La cobertura de
transporte corresponde a HTTP/1.1.

**2026-11-21 — respuesta MCP sin terminal tras HTTP 202 o 204.**
Con Finch, loopback y ETS, ambos estados registraban un efecto ya
observado como `:failed`. Ahora ese efecto queda `:unknown` y la
continuación `:uncertain`, con una sola petición de modelo y sin
repetir el efecto. El control con HTTP 403 conserva el fallo confirmado.
La sonda comprobó que `call_tool` y `tools/list` conservan
`{:error, {:http_status, status}}`. Pasaron 141 pruebas MCP offline,
ExDoc estricto y la validación de enlaces. Si se añade otro método a la
fase de petición, su API también deberá desenvolver el marcador
interno. La evaluación posterior de los errores HTTP figura arriba.

**2026-11-21 — gate integrado hasta la caída del proceso MCP HTTP.**
`bin/check --partitions 9` offline con `+S 2:2` pasó los nueve gates.
La suite completó 2.761 pruebas y excluyó 33 en 315 s de pared. Los
691 archivos coincidieron con el manifiesto de la captura. ExDoc,
enlaces, empaquetado local y aislamiento del paquete pasaron. Esta
captura incluye los cambios de memoria y la caída del proceso MCP. El
delta posterior de HTTP 202 y 204 se verificó con las focales citadas
arriba. La ejecución en serie sigue siendo la referencia de release.

**2026-11-21 — caída del proceso de petición MCP HTTP.** Con Finch en
loopback y ETS, el servidor registró un POST y recibió el acuse de un ping
SSE antes de detenerse el proceso local. El outcome pasó de `:failed` a
`:unknown` y el registro de `:claimed` a `:uncertain`. Hubo una petición
de modelo y un efecto. La sonda confirmó el cierre del socket, la limpieza
de pendientes, la reutilización del cliente y `:http_worker_down` en la
llamada directa. Pasaron 139 pruebas MCP offline y ExDoc estricto con
enlaces. El envío de `notifications/cancelled` se activa al vencer el
plazo o perder al llamante. Extenderlo a una caída del proceso de petición
queda pendiente de evaluar.

**2026-11-21 — forma y dirección de las respuestas MCP por stdio.**
Un error que llegaba como texto se registraba como `failed` y copiaba el
texto al historial. Ahora produce `:invalid_jsonrpc` y deja el efecto
`:unknown` y la continuación `:uncertain`. En un bloque con `method` y
`result` por delante del rechazo auténtico, se entrega el rechazo y se
evita la segunda petición al modelo. La sonda conservó el mapa de un
error válido y el descubrimiento posterior. Pasaron 138 pruebas MCP
offline, ExDoc estricto y la comprobación de enlaces. La proyección
posterior de diagnósticos para herramientas descubiertas figura arriba.

**2026-11-21 — versiones en los recibos CAS de memoria.**
Tres respuestas inválidas de un backend que acababa de escribir en ETS
cerraban la continuación y abrían otro turno. Ahora la versión negativa,
el cero con archivos y la versión positiva anterior dejan un solo efecto
`:unknown`, un registro `:uncertain` y una sola petición. Leer o precargar
archivos declarados con versión cero devuelve `:invalid_memory_record`.
La sonda mantuvo el éxito al limpiar un scope ausente, guardar un mapa
vacío con versión positiva y emitir un token positivo menor que el anterior.
Las cuatro regresiones fallan con el BEAM anterior. Pasaron 104 pruebas
focales offline y ExDoc estricto con enlaces.

**2026-11-21 — concurrencia de las matrices ETS de capacidad.**
Las matrices de agotamiento de Frame10 y de capacidad de secuencias se
solapan entre módulos. Cada módulo usa su propia tabla ETS y conserva
la ejecución secuencial de sus casos, los bordes de capacidad y los
oráculos de CAS. Con `+S 2:2` y semilla 37556, la fase de ExUnit de las
31 focales pasó de 206,9 a 109,6 s. La primera de nueve particiones
nativas pasó de 273,6 a 176,0 s de pared, con los mismos 271 casos
aprobados y 22 excluidos. El pico RSS subió de 354 a 392 MiB en las
focales y bajó de 536 a 449 MiB en esa partición. En dos semillas de
las focales, los 308 avisos `:DOWN` medidos llegaron en menos de 0,05 ms
frente al límite de 1000 ms. La medición cubre esa partición y las
focales. El tiempo del gate de nueve VMs depende de la última en terminar.
[Concurrencia entre módulos en ExUnit](https://hexdocs.pm/ex_unit/ExUnit.Case.html)

**2026-11-21 — opciones de precarga de memoria.**
Una errata en `:max_bytes`, una clave de texto y dos valores para el
presupuesto enviaban al modelo una nota que se omitía con 200 bytes.
La sonda con ETS y TestModel confirma que esas opciones ahora se
rechazan antes de leer el backend. Pasaron 38 pruebas focales y ExDoc
estricto. El validador de opciones distingue los mismos casos en
Elixir 1.18.4 y 1.20.0.

**2026-11-21 — precarga de memoria con heap limitado.**
Leer el scope de ETS cabía en 500.000 palabras de heap. Escapar un archivo
omitido de 425.000 bytes terminaba ese proceso. Ahora la precarga mide
primero los bytes brutos y solo escapa candidatos hasta el primer descarte.
Los dos controles que eliminaban una de esas condiciones volvieron a
agotar el heap. Las 1.600 salidas comparadas fueron idénticas en bytes.
En una sonda local de 31 llamadas por tamaño con `+S 2:2`, la mediana
pasó de 156 a 132 µs con 96 KiB almacenados y de 4,24 a 3,98 ms con 6 MiB.
La carga y validación siguen leyendo todo el scope. Pasaron 37 pruebas
focales offline y ExDoc estricto con enlaces.

**2026-11-21 — escrituras de memoria sin confirmación.**
Un backend que aplicó una escritura real en ETS y perdió la respuesta
dejaba un resultado exitoso y abría otro turno. Ahora el resultado queda
`:unknown` y la continuación `:uncertain`, con una sola escritura y una
sola petición del modelo. Pasaron 98 pruebas focales offline y ExDoc
estricto con enlaces. En una sonda con presupuesto activo sin límite,
la reconciliación autorizada reanudó el modelo sin repetir la escritura.

**2026-11-21 — gate integrado hasta el entorno MCP y corrección del oráculo.**
Las nueve particiones registraron 2750 aprobadas, 33 excluidas y una
aserción anterior al traslado de `RequestError.model` en 313 s. Los 691
archivos coincidían con el manifiesto inicial. La corrección solo cambió
esa prueba: exige el modelo en `RunError.partial.model` y conserva los
controles de privacidad de telemetría y `run!`. Pasaron las 47 focales de
regresión y Fallback. Los gates de ExDoc, enlaces, TAR y aislamiento se
completaron por separado tras el fallo del gate integrado. Esa captura es
anterior al cambio de escrituras de memoria.

**2026-11-21 — entorno y diagnóstico de arranque MCP por stdio.**
Un Port real recibía la variable sintética del anfitrión y rechazaba el
`:env` binario documentado. La opción inválida y el ejecutable ausente
incluían los argumentos de arranque en el error. Ahora el hijo recibe una
allowlist por defecto y los valores explícitos. La sonda comprobó UTF-8,
charlists, herencia explícita, borrado con `false` y motivos sin datos
privados. Pasaron 136 pruebas focales offline, ExDoc estricto y el perfil
stdio del SDK Python 2.2.0 desde la wheelhouse local, con limpieza
verificada. La calificación del Port es POSIX y el filtro opera sobre los
nombres presentes al preparar el arranque.

**2026-11-21 — claves JSON duplicadas en MCP por stdio.**
La sonda con `isError` repetido mediante un escape persistía éxito o fallo
según el orden. Con un ID único, el rechazo ahora deja un recibo, una
petición de modelo y el efecto `:uncertain`. Con dos IDs raíz, ambas
peticiones conservan su estado pendiente. Pasaron 134 pruebas focales
offline y ExDoc estricto con comprobación de enlaces. En una sonda local
de decodificación con siete tandas y `+S 2:2`, la mediana pasó de 2,81 a
3,55 µs por mensaje de 2.147 bytes y de 10,03 a 12,82 ms para 7.350.047
bytes de bloques de texto.

**2026-11-21 — respuesta JSON-RPC contradictoria por stdio.**
La sonda con un recibo y los dos miembros `result` y `error` daba
`:succeeded`, registro `:completed` y dos peticiones al modelo. Ahora
da `:unknown` y `:uncertain` con una sola petición. La llamada directa
devuelve `:invalid_jsonrpc`. Otra petición concurrente conserva su
respuesta y el cliente puede listar herramientas después. Pasaron 132
pruebas focales offline y ExDoc estricto con comprobación de enlaces.

**2026-11-21 — resultado MCP ilegible tras ejecutar la herramienta.**
Un servidor sintético registraba un recibo y devolvía el ID correcto con
contenido ilegible. HTTP y stdio dejaban un outcome `failed`. Ahora la
herramienta descubierta deja `:unknown` y la continuación `:uncertain`, con
un recibo y una sola petición al modelo. La llamada directa conserva su
error de formato. Un error JSON-RPC válido y un `isError: true` válido
siguieron como fallo confirmado. Pasaron 130 pruebas focales offline y
ExDoc estricto con enlaces. Las excepciones inesperadas de la proyección
siguen llegando por la ruta genérica de `:invalid_response`.

**2026-11-21 — diagnóstico de proveedor con un modelo voluminoso.**
Un modelo directo y un grupo Fallback con 20 KiB de estado desplazaban
el 401 y `Retry-After` con el marcador de la cota de 4 KiB. En buffered
y streaming, el run ahora conserva el error de proveedor y entrega el
modelo actualizado en `RunError.partial.model`. El siguiente chat sigue
alcanzando el respaldo. Pasaron 119 pruebas focales offline, incluidos los
bordes de retención, y ExDoc estricto con enlaces.

**2026-11-21 — estado de los candidatos de Fallback.**
Un 401 con estado actualizado instalaba el adaptador hijo en el Server
y el chat siguiente devolvía su 503 sin probar el respaldo. Ahora los
dos chats conservan el grupo y el segundo termina con el respaldo en
buffered y streaming. El reintento dentro de una petición usa el cursor
reportado y completa con el primario. En la sonda anidada, el error final
sin modelo conserva el estado reportado en el intento anterior. Pasaron
84 pruebas focales offline y ExDoc estricto con enlaces.

**2026-11-21 — gate integrado hasta la contabilidad de Fallback.**
`bin/check --partitions 9` completó las nueve fases con Elixir 1.20.0 y
OTP 29. Las particiones registraron 2738 pruebas aprobadas y 33 excluidas
en 348 s. Los 691 archivos coincidieron con el manifiesto al terminar.
Pasaron ExDoc, enlaces, TAR y aislamiento. La captura es anterior al
cambio de estado de candidatos, que tiene su verificación focal.

**2026-11-21 — uso parcial tras un fallo en Fallback.**
Un 504 seguido de una respuesta de cinco tokens permitía ejecutar una
herramienta bajo un límite estricto. El uso se presentaba como completo.
Ahora el límite estricto la bloquea por falta de cobertura. Con un límite
estimado de cuatro céntimos se mantienen el subtotal de cinco y el rechazo.
ReqLLM con HTTP local conservó dos POST y una admisión por modo. La sonda
de ETS mantuvo el subtotal tras aprobar y reanudar, con una ejecución de
la herramienta. El caso anidado conservó las cifras y el error tardío de
streaming siguió parcial. Pasaron 143 pruebas focales offline y ExDoc
estricto con enlaces.

**2026-11-21 — destino de la primera petición durable de Chat.**
Tras perder la primera respuesta, el mismo prompt y la misma clave de
idempotencia llegaban a otro servidor si cambiaba la URL de la instancia
o el valor por defecto del proveedor. Se reprodujo con OpenAI sin reasoning,
OpenAI `:none` y OpenRouter. Ambos perfiles Chat guardan la URL efectiva.
Las pruebas con HTTP local y ETS comprobaron el rechazo antes del claim,
el registro idéntico, cero POST al otro servidor y dos POST con la misma
clave al usar el destino original. Los bindings explícitos ya existentes
coincidieron byte por byte. Pasaron 270 pruebas focales offline y ExDoc
estricto con enlaces. Los registros pendientes sin evidencia de destino
requieren su configuración y release originales. La comprobación presupone
configuración estable durante el run y cubre la URL configurada. DNS, proxy,
transportes inyectados, cuenta y deduplicación dependen del despliegue.

**2026-11-21 — conservar el error del proveedor al agotar los respaldos.**
Un mismatch de historial ocultaba un 503 y bloqueaba el respaldo de un
Fallback exterior. En buffered y streaming se conserva el 503 original con
`Retry-After`. El grupo anidado completa con dos despachos y una admisión;
si todos los candidatos son incompatibles, se conserva el primer mismatch
con cero despachos. Las regresiones fallaron antes del cambio. Pasaron 51
pruebas focales offline y ExDoc estricto con comprobación de enlaces.

**2026-11-21 — preflight de Fallback antes del despacho y del claim.** Las
sondas buffered y streaming invocaban al candidato tras un rechazo. En ETS,
un candidato que rechazaba y dos rutas sin validador completaban el registro.
Ahora esas tres configuraciones dejan `:not_found` con cero peticiones. El
mismatch de destino permite completar con un respaldo y una petición, y la
ruta ordinaria acepta una hoja anidada sin callback. Si vence el plazo al
validar un respaldo, se conserva el error previo del proveedor. Pasaron 127
pruebas focales offline y ExDoc estricto con comprobación de enlaces.

**2026-11-21 — el plazo absoluto corta el IO activo de ReqLLM.** En loopback,
con un plazo de 500 ms y un límite por operación de 2500 ms, las dos rutas
recibían el terminal entre 759 y 776 ms. Ahora cierran el socket al vencer el
plazo, con un POST por ruta y texto parcial conservado en streaming. El modelo
devuelve timeout total y el run conserva `:deadline_exceeded`, incluso si el
modelo devuelve un error tras vencer el plazo. La regresión cubre también un
plazo que supera el intervalo máximo de espera de OTP en buffered. Pasaron
252 pruebas focales offline y ExDoc con enlaces. Las mediciones corresponden
al peer local y al IO de ReqLLM, con sus respectivas vías de limpieza.

**2026-11-21 — gate integrado hasta el plazo de ReqLLM.**
`bin/check --partitions 9` completó las nueve fases en Elixir 1.20.0 y OTP 29.
La suite offline pasó 2728 pruebas y registró 33 exclusiones en 335 s.
Los 458 archivos de runtime y tests coincidieron con el manifiesto de las
particiones. Pasaron ExDoc, enlaces, construcción del TAR y aislamiento.
La corrida en serie sigue siendo la referencia de release.

**2026-11-21 — revalidar el presupuesto después de los permisos.** Una
herramienta ordinaria escribía un recibo si el árbol agotaba su presupuesto
mientras esperaba aprobación. En las sondas concurrentes de tokens y coste,
el uso llegó a 8 con un límite de 5. El hijo conservó su éxito y la herramienta
pendiente quedó `:not_executed`, con cero recibos y los mismos contadores de
dos peticiones y dos llamadas reservadas. La regresión de un solo scheduler
falló por el recibo antes del cambio. El caso de abanico conserva el rechazo
en admisión al modelo y comprueba los descartes de herramientas pendientes
con contabilidad estricta. Pasaron 111 pruebas focales offline y ExDoc
estricto con enlaces. El control usa la contabilidad al admitir el despacho.

**2026-11-21 — respuesta sin confirmar en los controles de Server.**
`abort/1`, `abort_run/2`, `set_model/2`, `reset/1` y `checkpoint/1` conservan
la semántica de resultado incierto cuando se pierde la respuesta. La tabla
con un PID muerto detectó el exit antes del cambio. Las sondas confirmaron
que el reset guardó su revisión, el modelo quedó fuera de la respuesta y
el turno en cola terminó tras perderse el acuse de la cancelación dirigida.
Reinstalar el modelo después de un turno reinició el cursor de TestModel.
Pasaron 147 pruebas focales offline, 21 comprobaciones documentales y ExDoc
estricto con sus enlaces.

**2026-11-21 — gate integrado de resultados inciertos hasta Session.**
`bin/check --partitions 9` pasó sus nueve fases en Elixir 1.20.0 y OTP 29.
La fase offline aprobó 2724 pruebas y registró 33 exclusiones en 316 s.
Pasaron ExDoc, enlaces y la construcción y el aislamiento del TAR.
Los hashes coincidieron con el checkout antes del siguiente cambio en los
controles de Server. La corrida en serie sigue siendo la referencia
antes de una release.

**2026-11-21 — respuesta de una mutación de Session sin confirmar.**
La pérdida de la respuesta por timeout o caída del dueño exponía el comando
y la función de cambio al llamante, incluso tras guardar en ETS. Ambas
sondas devuelven ahora `{:error, :result_unconfirmed}`. Con `SharedState`
la causa saneada conserva el retorno `:unknown` y el registro
`:uncertain`, con una sola ejecución. La regresión restaura el contador
y la revisión de `complete_turn/4` y comprueba que su referencia ya
consumida impide recalcular el cambio. Las lecturas y las señales de enlace
conservan su semántica OTP. Pasaron 83 pruebas focales offline,
21 comprobaciones documentales y ExDoc estricto con enlaces.

**2026-11-21 — efectos inciertos en runs hijos.** Una llamada de herramienta
que devuelve el `RunError` de otro agente conserva `:unknown` cuando los
mensajes nuevos retenidos lo atestiguan. La sonda de la continuación
individual cambió de `:claimed` con resultado `failed` a `:uncertain` con
resultado `unknown`, con un solo recibo. La delegación conserva dos
peticiones y dos llamadas, y Jobs muestra el aviso en su diagnóstico
acotado. El rechazo con la misma causa y el historial importado son
controles. En la sonda de Composition, el efecto quedó sin resultado y
la recuperación del lease lo dejó incierto sin bindings de reintento.
Las dos regresiones fallaron antes de la corrección. Pasaron 110 pruebas
focales offline, 21 comprobaciones documentales y ExDoc estricto con enlaces.

**2026-11-21 — resultados sin confirmar al componer herramientas y Jobs.**
Una herramienta propagó el timeout de un chat interior y el registro exterior
quedó en `:claimed` con el efecto `:failed`. Al liberar el chat, ejecutó un
solo efecto. La misma sonda ahora deja el retorno `:unknown` y el registro
`:uncertain`, con la causa original y una sola petición exterior al modelo.
La regla compartida cubre el resultado y la entrega de Server y la admisión
de Jobs con ID. Jobs conserva su estado terminal y señala la incertidumbre
en el diagnóstico. Los controles de rechazo explícito conservan `:failed`.
Un Server ausente sigue produciendo un resultado conservador. Las dos tablas
reforzadas fallaron antes de la corrección. Pasaron 159 pruebas focales offline,
21 comprobaciones documentales y ExDoc estricto con sus enlaces.

**2026-11-21 — respuestas MCP stdio tras un ACK fallido.** El primer fallo al
responder a un ping cierra el transporte después de entregar las respuestas
completas del bloque, igual que se entrega el prefijo válido ante un frame
sobredimensionado. Así, solo las peticiones pendientes sin respuesta quedan
inciertas. El handshake conserva la prioridad del fallo de escritura.
Dos sondas fallaron antes y pasaron después en una copia aislada. La sonda
durable completó el registro con un efecto y dos peticiones al modelo.
La prueba del cliente confirma discovery y llamada directa en el mismo
bloque, una llamada sin respuesta y un solo intento de ACK.
Pasaron 127 pruebas MCP offline y ExDoc estricto con sus enlaces.

**2026-11-21 — escritura de registros de continuación.** `Record.encode/2`
devuelve el JSON que ya produjo para comprobar el límite con la reserva de
cierre. Pasar el binario de `Transition` a `Store` habría ampliado su interfaz
para resolver el mismo problema. En siete tandas por variante con
`+S 2:2`, la mediana al codificar 1,5 MB de texto escapado bajó de 131 a 119 ms.
La creación por la API pública de ETS pasó de 515 a 486 ms de mediana.
La sonda verificó los bytes persistidos, la lectura exacta y los límites
exacto y más un byte. `bin/check --partitions 9` pasó las nueve fases, incluida
la suite offline con 2722 pases y 33 exclusiones en 310 s, ExDoc, enlaces y
el TAR local con su control de aislamiento. El gate de referencia para una
release se ejecuta en serie.

**2026-11-21 — lectura de registros de continuación.** `Record.decode/2`
reutiliza `Tool.JSON.decode_unique/1` para obtener el mapa con claves únicas.
`Record.validate/2` comprueba después la identidad, la estructura y la
capacidad. Reutilizar el códec evita ligar el control de identidad de Store a
una lista de backends. En siete tandas por variante sobre ETS con `+S 2:2`,
las medianas de lectura bajaron de
268 a 228 µs para 1,4 kB, de 628 a 592 ms para 2,4 MB de texto escapado y de
22,1 a 20,1 ms para un registro Frame10 de 140 kB. Coincidieron los siete
resultados de control. Una prueba con duplicados escapados dentro de una lista
detectó la variante que comprobaba solo las claves de la raíz. ExUnit informó
50 y 77 pases en dos corridas focales. El lanzador de los 50 casos salió con 1
al buscar la variable para el acuse después de que ExUnit terminara.

**2026-11-21 — recuperación de ACK y de procesos detenidos.** El lease de los
tres casos de ACK perdido de Flow pasó de 10 a 6 s. El token comprueba la
operación y la llamada interrumpidas. Las dos VMs de delegación que se detienen
en el wrapper usan 8 s en vez de 20. Los códigos de salida identifican el
punto donde se detuvo cada VM. La sonda midió hasta 1,75 s desde el claim hasta
el fallo en Flow y 3,96 s en delegación. Los 12 casos pasaron con los mismos
resultados y su tiempo acumulado bajó de 154,4 a 117,3 s. Se conserva la
recuperación tras el vencimiento real y la comprobación de efectos sin repetición.

**2026-11-21 — preparación de registros históricos frame 9.** El lease inicial
de `capture_tools` pasó de 3000 a 1500 ms. Las pruebas recuperan el registro en
ETS después de que el lease vence y comprueban qué comando se interrumpió. El
caso de excepción exige `:stale_owner` y un testigo de que se invocó la herramienta.
La sonda con 1000 ms dejó un mínimo de 381 ms en 43 capturas. Los 55 casos
conservaron sus resultados y su tiempo acumulado pasó de 263,9 a 194,4 s.

**2026-11-21 — ajuste del número de particiones offline.** Con las mismas
fuentes, semilla y 18 schedulers repartidos entre VMs, la fase de ejecución
tardó 528 s con seis particiones nativas y 358 s con nueve. El reparto por
duración en seis VMs tardó 340 s y necesitó 16,3 s adicionales para descubrir
los archivos con Mix. Las tres corridas coincidieron caso por caso en los
188 archivos, con 2722 pruebas aprobadas y 33 excluidas. En este host se
recomiendan nueve particiones nativas. La diferencia observada de unos dos
segundos no justifica cargar perfiles y mantener un segundo reparto.

**2026-11-21 — memoria de las pruebas de capacidad Frame10.** El fixture
conserva el comando y el coste del primer máximo. En la sonda de agotamiento,
después del cierre y de recolectar basura, los 50 registros retenidos dieron
paso a un par. La memoria propia del proceso pasó de 9,6 a 0,37 MB y sus
binarios referenciados de 18,8 a 1,0 MB. El máximo siguió en 1.790.538 bytes,
en la revisión 47. Pasaron 33 pruebas offline con las lecturas exactas de ETS
y los casos de límite inferior, exacto y superior.

**2026-11-21 — suite offline en particiones locales.** `bin/check --partitions 6`
aprobó 2721 pruebas con las 33 exclusiones habituales en 546 segundos de pared,
frente a unos 33–34 minutos en las ejecuciones en serie registradas. Las seis
VMs comprobaron el mismo manifiesto de 691 archivos con árboles independientes.
Pasaron el harness, ExDoc, los enlaces y la construcción y aislamiento del TAR.
Los controles aislados devolvieron 2 con un fallo, 70 tras una salida 0 sin
acuse, y 143 con ambos hijos terminados tras SIGTERM. La ejecución integrada
precedió al lease final corto y a los tres últimos oráculos del núcleo. Pasaron
la prueba de lease y 39 focales del núcleo. El modo serie conserva las interacciones
entre archivos de distintas particiones.
[Particiones de Mix](https://github.com/elixir-lang/elixir/blob/v1.20.0/lib/mix/lib/mix/tasks/test.ex#L373-L399)

**2026-11-21 — coste y valor de la suite.** El inventario de ExUnit registró
2756 casos en 188 archivos. Se retiraron dos casos de reset y streaming
cubiertos por pruebas públicas con aserciones más fuertes. Las pruebas de
capacidad de Frame10 conservan el readback exacto de ETS después de cada
transición y reutilizan la reserva calculada. En un caso de 83 commits hubo
167 codificaciones y 164 decodificaciones, frente a 250 y 247. La prueba
de argumentos enteros comprueba el rechazo que ve el modelo y cero efectos.
Dos mutantes, uno que ejecuta la herramienta y otro que omite el diagnóstico,
pasaban antes y ahora caen por sus respectivas aserciones. También se fijaron
el reset de ambos contadores de uso, el estado del segundo resultado
estructurado que no se ejecuta y la entrega del resultado de streaming
cuando su observador lanza. La prueba del techo
de recibos mantiene los CAS reales y conserva los 1024 recibos al recuperar y
cancelar. Un lease final corto bajó su focal de 60,1 a 20,5 segundos.

**2026-11-21 — pérdida de respuesta al cerrar MCP stdio.** Un proceso Python
escribió un recibo y emitió un frame mayor que el límite. Un segundo caso
escribió la petición y falló al contestar un ping. Ambos pasaron de
`:failed` con registro reclamado a `:unknown` con registro incierto en ETS.
Un fallo de la escritura propia conservó `:failed` con cero recibos.
El cliente directo conserva la causa y el prefijo de respuestas válidas.
Pasaron 127 pruebas MCP offline, 21 ejemplos y ExDoc estricto con enlaces.
[Tramas en MCP stdio](https://modelcontextprotocol.io/specification/2024-11-05/basic/transports#stdio)

**2026-11-21 — respuesta sin confirmar tras un HTTP 200 de MCP.** JSON ilegible,
un 403 del POST de control y la pérdida del socket después de un ping dejaron
un recibo por caso y `failed` en ETS. Las tres rutas guardan ahora `unknown`
y dejan el registro `:uncertain`. El 403 del POST propio y el error JSON-RPC
del ID correcto siguen siendo fallos. Pasaron 126 pruebas MCP offline, 21
ejemplos y ExDoc estricto con enlaces. Quedan fuera las pérdidas de transporte
sin un acumulador que acredite el HTTP 200 y los errores de validación de un
resultado ya correlacionado. El SDK
de Python también distingue el fin de SSE sin terminal en el transporte.
[Cliente Streamable HTTP del SDK](https://github.com/modelcontextprotocol/python-sdk/blob/main/src/mcp/client/streamable_http.py)

**2026-11-21 — pérdida de respuesta al expirar una sesión MCP HTTP.** Con
loopback y ETS, tanto el 404 de otra llamada como el 404 del POST de respuesta
a un ping dejaban un recibo remoto y un resultado durable `failed`. Ahora
ambos producen `:session_invalidated`, ToolReturn `:unknown` y registro
`:uncertain`, con un solo recibo y sin repetición al reconectar. El 404
propio observado conserva `:session_expired`. Pasaron 121 pruebas MCP
offline, 21 ejemplos de documentación y ExDoc estricto con enlaces.
[Gestión de sesiones MCP](https://modelcontextprotocol.io/specification/2025-06-18/basic/transports#session-management)

**2026-11-21 — diagnósticos de Jobs para el modelo.** La sonda encontró el
marcador privado en `Job.error`, `job_status` y la notificación tras una
excepción, un throw, un exit, la muerte del worker y errores de checkpoint,
proveedor o subagente. Tras el cambio, el marcador quedó fuera de las tres
salidas en todos los casos. La interrupción muestra su categoría y pide
comprobar los efectos. La prueba de plazo devuelve `:deadline_exceeded` y
el control explícito entrega el texto elegido por el callback. Pasaron 121
pruebas offline, 21 ejemplos, la receta de jobs y ExDoc estricto con enlaces.
Jido también ofrece diagnóstico operativo con redacción y permite elegir
cuándo mostrar los valores. [Depuración en Jido](https://jido.run/docs/guides/debugging-and-troubleshooting#debug-levels)

**2026-11-21 — acuse de alta para el llamante de Jobs.** Un gestor suspendido
hacía salir a `Jobs.start/4` a los cinco segundos con el nombre y la función
del trabajo en el diagnóstico. Al reanudarlo, el trabajo terminaba con un
solo efecto. Ahora el llamante recibe `{:error, {:delivery_unconfirmed, id}}`
y puede consultar ese mismo resultado. Un PID que ya murió devuelve
`{:error, :unavailable}`. La regresión entregó el mensaje después de que el
llamante perdiera la respuesta y recuperó el resultado por ID. Pasaron 114
pruebas offline, 21 ejemplos, la receta de jobs y ExDoc estricto con enlaces.
Jido AI también conserva un ID en el handle que permite esperar una petición
concreta. [Jido.AI.Request](https://jido-ai.hexdocs.pm/Jido.AI.Request.html#create_and_send/3)

**2026-11-21 — opciones inequívocas en las decisiones de Continuation.**
Con ETS, dos valores de `:authorize` permitían aprobar por ID o por
`ApprovalRequest`, y recuperar un lease vencido. Ahora ambas aprobaciones
conservan la revisión 6 y la recuperación conserva la 2. La sonda con Store
observado confirmó que las seis operaciones administrativas rechazan claves
desconocidas antes de leer o autorizar. Las opciones compartidas de Flow
siguen admitiendo ID y revisión en el reintento del efecto, que se vincula
a los valores de su referencia. Pasaron 805 pruebas offline, 21 ejemplos de
documentación, la receta de jobs y ExDoc estricto con enlaces en Elixir
1.20.0/OTP 29. Temporal valida las decisiones de aprobación
antes de registrarlas en el historial.
[Validación de decisiones en Temporal](https://docs.temporal.io/develop/java/nexus/development-walkthrough/add-messaging)

**2026-11-21 — fin de turnos visible para los suscriptores de Session.** Una
política finita devolvía `{:ok, :done}` en `end_turn/2` y no publicaba eventos.
Ahora emite `:session_done` en la misma revisión que los cambios que agotan
la política. Con ETS, la salida del último participante publicó primero
`:participant_left`. Ambos eventos coincidieron con la revisión confirmada.
El reinicio restauró `:done` sin repetir el evento. También se verificó la
secuencia del arranque vacío. Pasaron 119 pruebas offline, 21 ejemplos y
ExDoc estricto con enlaces. Jido también permite observar el fin del trabajo
mientras el proceso sigue vivo, con una espera explícita.
[Finalización en Jido](https://jido.run/docs/concepts/agent-runtime#completion-detection)

**2026-11-21 — opciones de arranque de Server y Session.** En la sonda ETS,
`stroe:` y un `:store` duplicado permitían confirmar cambios que desaparecían
al reiniciar. Los dos procesos rechazan ahora esas listas antes de registrarse
o consultar el Store. Con una sola opción `:store`, el Server recuperó dos
mensajes y la Session recuperó el contador actualizado. La vía supervisada
devolvió el error de arranque. La auditoría de 134 llamadas literales de
ExAgent no encontró claves sobrantes. Pasaron 273 pruebas offline, 21 ejemplos
de documentación y ExDoc estricto. Jido también valida las opciones de su
proceso de agente al arrancar. [Opciones de AgentServer](https://jido.hexdocs.pm/Jido.AgentServer.Options.html)

**2026-11-21 — verificación integrada del lote de admisión y continuación.**
Pasaron 2707 pruebas offline con 33 exclusiones de PostgreSQL y proveedores
reales en Elixir 1.20.0/OTP 29, semilla 37556. Las seis particiones usaron copias
independientes. La primera pasada encontró tres pruebas que aún enviaban
opciones reservadas al Server. Las llamadas de observabilidad y ReqLLM se
ajustaron a la API y se volvieron a ejecutar sus dos particiones completas.
El manifiesto de 691 archivos confirmó que solo cambiaron esos dos fixtures.
También pasaron el harness finito, 21 ejemplos de documentación, ExDoc estricto,
la comprobación de enlaces, la construcción y el aislamiento del TAR. El TAR
contiene `usage-rules.md` y las dos guías que referencia.

**2026-11-21 — opciones de paso antes de reclamar una continuación.** En ETS,
una política inválida dejaba un ID nuevo reclamado. Al reanudar un lote
aprobado, avanzaba una revisión, reservaba el saldo y llamaba al codec.
Un límite de concurrencia de texto quedaba oculto por el límite guardado y
permitía ejecutar el efecto. Composition y Flow reutilizan la validación de
ámbito antes de la primera escritura. En la sonda, los IDs nuevos quedaron
ausentes y los registros listos conservaron revisión y reserva. La misma
referencia completó cada flujo después de corregir las opciones, con un efecto
y un estimador de aridad uno. Pasaron 121 pruebas offline fuera de la suite de
admisión de Flow y sus 38 pruebas tras aislar la instrumentación del fixture.
También pasaron 21 comprobaciones de documentación y ExDoc estricto.
Jido Action 3 beta permite validar los contratos
de Actions y subflujos antes de ejecutarlos, y Temporal permite rechazar un
Update antes de incorporarlo a su historial. [Validación de flujos en Jido](https://jido-action.hexdocs.pm/3.0.0-beta.12/flow-inspection.html#validate-structure-or-targets) · [Validadores de Updates en Temporal](https://docs.temporal.io/develop/java/nexus/development-walkthrough/add-messaging)

**2026-11-21 — tipo de las políticas de herramientas.** `permissions: false`
permitía un efecto en un turno directo y en uno delegado. Un mapa plano con
`default: :deny` fallaba después de llamar al modelo. Los ámbitos de ejecución
rechazan ahora ambos valores y las restricciones heredadas inválidas. La sonda
registró cero peticiones del agente afectado y cero efectos. ETS mantuvo ausente
el registro nuevo y la regresión de Composition mantuvo la revisión lista para
reanudar. Pasaron 249 pruebas offline con avisos tratados como errores,
21 comprobaciones documentales y ExDoc estricto. Jido AI permite que una
estrategia restrinja la política de efectos
devueltos. OpenAI Agents SDK gestiona las aprobaciones de herramientas anidadas
desde el run exterior. [Políticas de efectos de Jido AI](https://jido-ai.hexdocs.pm/2.1.0/Jido.AI.Effects.html#intersect_policies/2) · [Aprobaciones en Agents SDK](https://openai.github.io/openai-agents-python/human_in_the_loop/)

**2026-11-21 — opciones de ejecución y de admisión.** Una política escrita
como `:permission` o un `:permissions` duplicado dejaban ejecutar una
herramienta en `ExAgent.run/3` y `Server.chat/3`. Las cuatro sondas ahora
devuelven `ArgumentError` con el nombre de la clave y cero efectos. El Server
conserva intactos el número y los bytes de las solicitudes pendientes. Resume
carga su propio registro y las opciones inválidas dejan intacta la continuación
lista para reanudar. Pasaron 273 pruebas offline, 21 de documentación y ExDoc
estricto. El Runner de OpenAI Agents SDK también declara opciones de ejecución
nombradas en su API. [Opciones de Runner](https://openai.github.io/openai-agents-python/ref/run/)

**2026-11-21 — opciones de definición del agente.** Una política `:deny`
pasada a `ExAgent.new/1`, una errata de `:max_steps` o un límite duplicado
dejaban ejecutar una herramienta. La validación de claves ahora detiene la
construcción antes de expandir skills o resolver el modelo y solo muestra los
nombres inválidos. Las sondas posteriores registraron cero efectos y los
controles aplicaron la política y el límite correctos. La auditoría de 731
llamadas literales encontró una opción ignorada en una prueba de búsqueda,
que se retiró. Pasaron 208 pruebas offline, 21 de documentación y ExDoc
estricto. Jido también distingue el agente como dato y valida su estado
mediante un esquema. [Contratos de agentes en Jido](https://jido.run/docs/concepts/agents)

**2026-11-21 — portabilidad de respuestas de modelo persistidas.** Reconciliar
una respuesta con claves en colisión, valores átomo o un fragmento podía
convertir argumentos previamente rechazados en una llamada ejecutable.
La sonda recuperó esos registros y observó un efecto por fila antes del cambio.
La comprobación compartida valida los argumentos antes de serializar y el JSON
resultante antes de confirmarlo. En ETS, las respuestas nuevas inválidas
conservaron solo el intento de modelo sin confirmar. La reconciliación
conservó el registro incierto exacto. Una clave átomo única se normalizó al
restaurar y ejecutó un efecto. El texto de argumentos malformado siguió siendo
reparable. Pasaron 121 pruebas offline, 21 de documentación y ExDoc estricto.
Durable Functions también conserva entradas y salidas serializadas para usar
durante la reanudación. [Persistencia en Durable Functions](https://learn.microsoft.com/en-us/azure/durable-task/durable-functions/durable-functions-serialization-and-persistence#types-of-data-that-are-serialized-and-persisted)

**2026-11-21 — claves repetidas en argumentos JSON.** Una misma clave escrita
con y sin escape llegaba como un solo valor a la herramienta y podía crear una
aprobación en ETS. Con el JSON original, el decodificador devuelve `uniqueKeys`
antes de construir el mapa. La sonda de TestModel confirmó cero efectos y cero
aprobaciones. La envoltura rechaza la entrada ambigua que recibe cruda.
OpenAI Chat con ReqLLM 1.31 colapsó las claves antes de entregarlas a ExAgent
en buffered, SSE y SSE fragmentado, incluido el escape. Pasaron 121 pruebas
offline, 21 de documentación y ExDoc estricto. I-JSON define los duplicados
después de interpretar escapes. [RFC 7493 §2.3](https://www.rfc-editor.org/rfc/rfc7493#section-2.3)

**2026-11-21 — límite de llamada antes de decodificar argumentos.** En un run,
una continuación individual y una Composition, una llamada con JSON truncado
producido por un hook medía 8.374 bytes frente a un límite de 8.192. El runtime
decodificaba el JSON y consumía un reintento que podía acabar en éxito.
Se adelanta la comprobación existente. La traza
pasó de una llamada a `Jason.decode/2` a cero para JSON por encima del límite,
válido o malformado. Ambos casos registraron `:not_executed` sin segunda petición
ni efecto. Composition guardó `preparation_retention` y el marcador de tamaño.
Los controles dentro del límite ejecutaron o pidieron corrección según el JSON.
Pasaron 113 pruebas offline, 21 de documentación y ExDoc estricto. Jido.Exec
valida los parámetros antes de llamar la Action. Python recomienda limitar el
tamaño de la entrada antes de procesar JSON.
[Pipeline de Jido](https://jido.run/docs/concepts/execution) · [Decodificación JSON en Python](https://docs.python.org/3/library/json.html)

**2026-11-21 — argumentos rechazados tras un hook.** Un argumento privado
introducido por `before_tool_execute` llegaba a la siguiente petición del
modelo y al registro de ETS si el decodificador o el esquema lo rechazaban.
El retorno `:validation_error` usa un aviso fijo cuando el hook cambia los
argumentos. La sonda conservó el detalle del esquema para los argumentos
originales, la causa acotada al agotar reintentos y un solo efecto al
corregir la llamada. Los dos marcadores dejaron de aparecer en las peticiones,
en el historial y en el Store. Pasaron 171 pruebas focales offline, 21 de
documentación y ExDoc estricto. AI SDK también permite que el modelo corrija
en el siguiente paso una llamada rechazada.
[Reparación de llamadas en AI SDK](https://ai-sdk.dev/docs/ai-sdk-core/tools-and-tool-calling#tool-call-repair)

**2026-11-21 — diagnóstico del hook previo a la herramienta.** Una excepción
o un throw en `before_tool_execute` copiaba valores de `ctx.deps` al historial
y al journal aunque no hubiera ejecutado la herramienta. El retorno
`:not_executed` muestra ahora un aviso fijo y la aplicación conserva la causa
acotada en `RunError`. En la sonda ordinaria y durable, el marcador dejó de
aparecer en el JSON. El Store siguió registrando un retorno confirmado de
pre-dispatch `not_executed` y el control conservó el error de identidad.
Pasaron 99 pruebas offline, 21 de documentación y ExDoc estricto. El Agents SDK
de OpenAI también recibe contexto en un hook previo a la llamada local.
[Hooks de herramientas en Agents SDK](https://openai.github.io/openai-agents-python/ref/lifecycle/)

**2026-11-21 — diagnóstico de interrupciones de herramientas.** Una
excepción de una dependencia, un throw o un exit podía copiar valores del
contexto al historial o al journal. Los retornos `:unknown` generados por
interrupciones muestran un aviso fijo. La causa acotada permanece en
`RunError`. Un resultado confirmado conserva su contenido, los timeouts
conservan `":timeout"` y los retornos explícitos conservan su diagnóstico.
La sonda ordinaria y durable comprobó que el marcador privado queda fuera
del JSON y del registro, con una sola ejecución y los mismos estados
persistidos. Pasaron 119 pruebas offline focales, 21 de documentación y
ExDoc estricto. El SDK de Agents de OpenAI también usa un mensaje fijo en
su manejo predeterminado de excepciones de herramientas. [Diagnóstico predeterminado en Agents SDK](https://openai.github.io/openai-agents-python/ref/tool/#agents.tool.default_tool_error_function)

**2026-11-21 — herramientas declaradas antes de abrir la continuación.**
Un esquema inválido creaba un registro reclamado con un ID nuevo y un
nombre duplicado pasaba uno completado a reclamado. Ningún caso había
llamado al modelo. La preparación se hace ahora antes de abrir el Writer
y el loop reutiliza los validadores. En ETS se conservó la ausencia del
ID o el registro completado exacto. Un elemento malformado conservó el
RunError operativo. Los tres casos admitieron un run corregido con el
mismo ID. Pasaron 145 pruebas offline focales, 21 de documentación y ExDoc
estricto. Step Functions también permite validar una definición antes de
crear el recurso. [Validación de definiciones en Step Functions](https://docs.aws.amazon.com/step-functions/latest/apireference/API_ValidateStateMachineDefinition.html)

**2026-11-21 — invocación de herramientas restauradas.** En ETS, una función
ausente o con aridad incorrecta dejaba el efecto incierto. El error de aridad
copiaba un marcador de las dependencias al historial y al registro.
Los controles inválidos de timeout y concurrencia dejaban ejecutar el efecto
con valores por defecto. La restauración aplica la misma validación que
una petición nueva y conserva el error específico. Las cuatro filas
mantuvieron el registro aprobado y su saldo. El marcador no llegó al historial
ni al Store. Corregir la definición y reutilizar la referencia ejecutó un efecto.
Pasaron 112 pruebas offline focales, 21 de documentación y ExDoc estricto.
Jido Exec también comprueba que la Action exporta el callback requerido antes
de ejecutarla. [Pipeline de ejecución de Jido](https://jido.run/docs/concepts/execution)

**2026-11-21 — nombres de herramientas al reanudar.** En ETS, un duplicado
en el agente rechazaba la reanudación después de reclamar el lote. Un duplicado
en `:rehydrate_tools` ejecutaba el último callback en un lote aprobado. La
restauración comprueba ambos catálogos al indexarlos y devuelve
`{:duplicate_tool_name, name}`. Las tres combinaciones de la regresión
conservaron exactamente la revisión y el saldo, sin efectos. Con el catálogo
corregido, la misma referencia ejecutó el callback esperado una sola vez.
Pasaron 100 pruebas offline focales, 21 de documentación y ExDoc estricto.
Jido valida la configuración de sus Actions al compilar. En ExAgent, esta
comprobación se aplica también al catálogo que el host reconstruye al reanudar.
[Definición de Actions en Jido](https://jido.run/docs/concepts/actions)

**2026-11-21 — límite de pasos antes del claim.** Reanudar un lote aprobado
con `on_max_steps: :final` y un límite de un paso reservaba el saldo de
casi 20 segundos antes de rechazarlo. Tras vencer el lease, `recover/3`
dejaba el saldo agotado aunque no se hubiera ejecutado ninguna llamada.
El rechazo se comprueba ahora antes de abrir el Writer. En la sonda, el
registro conservó la revisión 7 y los 19.976 ms disponibles. Reanudar con la
misma referencia y el límite corregido completó con un efecto y una petición
de modelo. El control `:error` ejecutó el lote antes de aplicar el límite
al paso siguiente. Pasaron 81 pruebas focales, 21 de documentación y ExDoc
estricto. Temporal también admite rechazar Updates antes de escribirlos en
el historial. [Validación de Updates en Temporal](https://docs.temporal.io/develop/java/nexus/development-walkthrough/add-messaging)

**2026-11-21 — recibos en el parcial de un lote reanudado.** Con dos
efectos confirmados y una llamada pendiente, el límite de plazo o de pasos
marcaba las tres como `:not_executed`. El parcial conserva ahora los
retornos confirmados y marca solo la llamada que no arrancó. Si el lote
no cabe en el historial, devuelve el prefijo y la causa del fallo. ETS
conserva los recibos y, cuando el plazo impide adquirir el lote, la misma
revisión. La sonda de Session también devuelve `:succeeded` para la edición
reconciliada, con una sola mutación. Pasaron 2690 pruebas en la suite offline
iniciada antes del caso de límite de pasos, 103 focales con ese caso incluido
y 21 de documentación. ExDoc verificó enlaces y el índice `llms.txt`.
El redrive de Step Functions también reutiliza los resultados de pasos
exitosos al continuar. [Redrive de Step Functions](https://docs.aws.amazon.com/step-functions/latest/dg/redrive-executions.html)

**2026-11-21 — checkpoint de Session devuelto por una herramienta.** ETS guardó
una edición y perdió el acuse. Tanto el run ordinario como el persistido
mostraban `:failed` y copiaban el estado privado al retorno de herramienta.
Ahora el retorno es `:unknown` con texto fijo, también al recibir
`{:unknown, checkpoint_error}`. El registro persistido pasa a `:uncertain`
y la causa acotada queda en el error del host. Tras confirmar el checkpoint y
reconciliar, la reanudación completó con un solo cambio. Con presupuesto activo
agotado devolvió `:deadline_exceeded` con el mismo recuento y el Store conservó
el recibo `succeeded`. La entrada anterior registra el ajuste del parcial.
Pasaron 83 pruebas
offline, 21 de documentación y ExDoc estricto. Temporal también identifica la
pérdida del acuse tras completar una actividad como un caso que puede repetir
efectos. [Definición de Activity](https://docs.temporal.io/activity-definition)

**2026-11-21 — acuse perdido de una decisión de aprobación.** Tras guardar la aprobación en ETS y detener el Server antes del acuse, el exit de OTP incluía el contexto privado del actor. `Server.decide/3` devuelve ahora `{:error, :result_unconfirmed}` y la receta LiveView presenta ese estado. El Store conservó una sola revisión nueva y el replay exacto tras reiniciar devolvió el mismo registro. El efecto se ejecutó una vez al reanudar explícitamente. Pasaron 65 pruebas offline, las 21 pruebas de documentación, ExDoc estricto y la sonda de la receta con LiveView 1.2.14. Temporal también acota la deduplicación de sus actualizaciones por ID a una misma ejecución. [Alcance del ID en Temporal](https://docs.temporal.io/design-patterns/entity-workflow#common-pitfalls)

**2026-11-21 — resultado síncrono sin confirmar en Server.** El timeout de `chat/3` propagaba el prompt y las opciones en la salida de OTP. La caída del Server durante `resume/2` propagaba las dependencias por la misma vía. Ambos casos ahora devuelven `{:error, :result_unconfirmed}`. Con TestModel, el chat terminó tras vencer la espera y emitió un único terminal correlacionado. Con ETS, la caída durante resume dejó el resultado de la herramienta confirmado y un solo efecto. Pasaron 86 pruebas de Server, continuaciones de Server y Jobs, las 21 de documentación y ExDoc estricto en Elixir 1.20.0/OTP 29. Jido también devuelve un error estructurado cuando expira su espera de finalización. [Diagnóstico de timeouts en Jido](https://jido.run/docs/guides/debugging-and-troubleshooting#timeout-diagnostics)

**2026-11-21 — acuse de admisión asíncrona del Server.** Con cada uno de los tres métodos asíncronos, el motivo de salida de OTP incluía el prompt y las opciones al vencer la espera o al llamar a un PID muerto. Ahora el llamante recibe `{:error, :delivery_unconfirmed}`. Tras reactivar cada Server suspendido hubo un terminal correlacionado y un único efecto. El ejemplo LiveView distingue ese resultado de un rechazo, comprobado con Phoenix LiveView 1.2.14 y un destinatario que cae antes de responder. Pasaron 84 pruebas de Server, continuaciones de Server y Jobs, las 21 pruebas de documentación y ExDoc estricto en Elixir 1.20.0/OTP 29. La espera síncrona de `chat/3` todavía conservaba el diagnóstico de OTP en esta unidad. [Llamadas y salidas en GenServer](https://hexdocs.pm/elixir/GenServer.html#call/3)

**2026-11-21 — reintentos ofrecidos por raíces Composition y Flow.** Con ETS, una herramienta con un recibo y resultado incierto dejaba un binding visible en cada raíz, aunque la reconciliación y el reintento se rechazaban. Ahora las dos consultas ofrecen cero bindings. Solicitar el reintento con el binding anterior o la reconciliación con el recibo conservó las revisiones 10 y 12 y el único efecto en cada caso. El agente individual pudo reconciliar el recibo y finalizar con un efecto. Pasaron 24 pruebas focalizadas en Elixir 1.20.0/OTP 29 y ExDoc estricto. La guía distingue recuperar un lease vencido de resolver un efecto incierto. Step Functions también especifica la elegibilidad por estado de su operación de recuperación. [Elegibilidad de redrive](https://docs.aws.amazon.com/step-functions/latest/dg/redrive-executions.html#redrive-eligibility)

**2026-11-21 — pausa y fallo en el ejemplo de migración.** Con TestModel y ETS, la rama que aceptaba cualquier `{:ok, result}` llamaba al callback de entrega con `nil`, aunque había una aprobación pendiente y cero efectos. El ejemplo ahora entrega la salida de `:succeeded`, devuelve la referencia de `:paused` y conserva el motivo y el progreso parcial para reconciliar dentro de la aplicación. Se mantuvo el bloque de migración para que pueda probarse con los callbacks del host. Las 21 pruebas de documentación pasaron en Elixir 1.20.0/OTP 29. La prueba del bloque confirmó las tres ramas y un único efecto en el caso de error. ExDoc estricto validó HTML, Markdown, EPUB y la entrada en `llms.txt`. LangGraph también muestra cómo distinguir una ejecución interrumpida de su resultado final. [Interrupciones de LangGraph](https://docs.langchain.com/oss/python/langgraph/interrupts#resuming-interrupts)

**2026-11-21 — receta de aprobación desde una dependencia instalada.** En una aplicación Mix temporal con el TAR local, el comando de la guía buscaba el ejemplo en la raíz de la app y fallaba con `No such file`. La receta enlazada ahora da la ruta dentro de `deps/exagent` y la del checkout. Ambos comandos imprimieron `PASS continuation job` tras comprobar la pausa sin efecto, la aprobación autorizada y el único efecto tras la reentrega. Pasaron las 21 pruebas de documentación, ExDoc estricto y el enlace al ejemplo desde el índice `llms.txt`. Jido también acompaña la instalación desde una app Mix con una prueba y su salida esperada. [Verificación de instalación de Jido](https://jido.run/docs/getting-started/installation#verify-installation)

**2026-11-21 — proyección de resultados de herramienta en ReqLLM.** Al capturar el cuerpo HTTP con stock Chat, `Date`, `Decimal` y los átomos aparecían entre comillas JSON durante el run y como texto al cargar el mismo historial. El adaptador ahora envía como texto cualquier resultado que codifica como string JSON. El historial vivo conserva los tipos del host. En Elixir 1.18.4 y 1.20.0 coincidieron los ocho casos de la sonda antes y después de cargar el historial, incluida una fecha anidada en un objeto. Pasaron 98 pruebas offline. AI SDK también distingue el texto enviado al modelo de los valores JSON. [Tipos de resultado de AI SDK](https://ai-sdk.dev/docs/reference/ai-sdk-core/model-message#toolresultoutput)

**2026-11-21 — marca de omisión en hooks de herramientas.** Una marca mal formada introducida por `after_tool_execute` volvía inserializable el historial ordinario, derribaba al escritor en una continuación individual y detenía un Flow después de confirmar un efecto. Una marca bien formada e inventada también impedía usar el historial. Ahora se adopta el contenido validado y se conserva la marca que pertenece al retorno del runtime. Las sondas en Elixir 1.18.4 y 1.20.0 completaron los tres recorridos con dos peticiones y un recibo, y el Flow entregó el texto transformado al modelo. Pasaron 144 pruebas offline y ExDoc estricto con sus enlaces. Jido AI exige una forma canónica tras los interceptores, y AI SDK permite proyectar la representación que recibe el modelo. [Interceptores de Jido AI](https://jido-ai.hexdocs.pm/tool_calling_with_actions.html#transform-agent-tool-calls-and-results) · [Representación de resultados en AI SDK](https://ai-sdk.dev/docs/ai-sdk-core/tools-and-tool-calling)

**2026-11-21 — IDs de herramienta al reconciliar un modelo.** La reconciliación aceptaba IDs ausentes, duplicados o de 513 bytes y dejaba el registro listo. Al reanudar, los tres casos fallaban después del claim y el duplicado llegó a producir un recibo. Ahora se valida la evidencia original antes de escribir. En Elixir 1.18.4, los tres registros ETS guardados antes del cambio se rechazaron con cero efectos y la misma revisión. El control Unicode completó con dos peticiones y un solo recibo. Pasaron 178 pruebas offline en Elixir 1.20.0 y ExDoc estricto con sus enlaces. Jido AI conserva el ID durante la transformación de argumentos, y LangGraph lo usa para asociar cada llamada a su resultado. [Identidad de llamadas en Jido AI](https://jido-ai.hexdocs.pm/tool_calling_with_actions.html#transform-agent-tool-calls-and-results) · [Implementación de ToolNode en LangGraph](https://github.com/langchain-ai/langgraph/blob/main/libs/prebuilt/langgraph/prebuilt/tool_node.py)

**2026-11-21 — codificación de respuestas en continuaciones.** En ETS, el UTF-8 inválido y los PID en metadatos o argumentos derribaban al escritor y a quien ejecutaba el run. La sonda directa en Elixir 1.18.4 y la de streaming en 1.20.0 devuelven ahora `:invalid_checkpoint_response`, con historial serializable, una petición de modelo pendiente y cero intentos de herramienta. Incluyen el caso de un hook que introduce UTF-8 inválido y el control portable, que completó con dos peticiones y un recibo. Pasaron 139 pruebas offline, incluido el reintento por argumentos ASCII malformados, y ExDoc estricto con sus enlaces. LangGraph también define la serialización como una frontera de sus checkpoints. [Serialización de checkpoints de LangGraph](https://reference.langchain.com/python/langgraph/checkpoints#serialization)

**2026-11-20 — IDs de llamadas de herramienta aptos para el historial.** Con un ID en UTF-8 inválido, los runs ordinarios ejecutaban un efecto y dejaban historial inserializable. En ETS, el escritor caía antes de guardar la respuesta del modelo. Los tres modos ahora devuelven `:invalid_tool_call_id` tras una petición y cero efectos, tanto con UTF-8 inválido como con 513 bytes. En durable queda el intento del modelo en `:executing` sin un intento de herramienta. Unicode y el límite de 512 bytes conservaron el ID exacto, con un solo efecto y dos peticiones. Pasaron 107 pruebas focales en Elixir 1.20.0, las 29 pruebas de core en 1.18.4 y ExDoc estricto con enlaces. AI SDK también usa el mismo ID textual para unir la llamada al resultado. [Contrato de mensajes de AI SDK](https://ai-sdk.dev/docs/reference/ai-sdk-core/model-message)

**2026-11-20 — el gestor aplica el plazo de Jobs.** Suspendido el gestor, un trabajo con plazo de 100 ms siguió vivo a los 140 ms. Con un handler síncrono de telemetría de otro trabajo, un plazo de 200 ms también permitió escribir un recibo después de 250 ms y terminar como `:succeeded`. El temporizador actual encola el corte en el propio gestor. Queda documentado en la API y la guía. Si un consumidor necesita que el corte sea independiente del buzón, un proceso que monitorice al worker puede salir con él o, al vencer el plazo, marcar el timeout antes de enviar `:kill`. La marca permite distinguir el plazo de una muerte externa y mantiene el estado verificable sin dejar temporizadores tras perder al gestor. Oban programa una señal al ejecutor. [Ejecutor de Oban 2.24.1](https://github.com/oban-bg/oban/blob/v2.24.1/lib/oban/queues/executor.ex#L128)

**2026-11-20 — verificación integrada de plazos, eventos y Jobs.** En Elixir 1.20.0/OTP 29 pasaron 2677 pruebas con avisos de compilación tratados como errores y 33 exclusiones de PostgreSQL y proveedores reales. Las seis particiones de Mix usaron directorios separados y el mismo manifiesto de 467 archivos de código, pruebas y configuración. También pasaron ExDoc estricto, la revisión de enlaces y el aislamiento del TAR local.

**2026-11-20 — opciones de trabajos en segundo plano.** Con un trabajo que escribe a los 100 ms, una errata en el plazo de 20 ms, una clave string y un plazo duplicado dejaron que se escribiera el recibo. El plazo válido dio `:timeout` con cero recibos. La errata en la herramienta creada con `Jobs.background/2` también dejó que se escribiera. La admisión y los tres constructores de Jobs ahora rechazan estas configuraciones. Las 38 pruebas de Jobs pasaron en Elixir 1.18.4 y 1.20.0. Oban también expone la duración máxima de ejecución como contrato del trabajo. [Plazos de Oban.Worker](https://oban.hexdocs.pm/Oban.Worker.html#module-execution-timeout)

**2026-11-20 — estado de la herramienta en PubSub y telemetría.** En un lote de seis llamadas, cinco compartían `success: false`. La denegación produjo cero invocaciones y la pérdida de confirmación dejó un recibo externo. El evento del Server y los metadatos de `[:exagent, :tool, :stop]` ahora conservan el estado individual que ya tenía el historial. Coincidieron los seis estados en el historial, PubSub, su JSON y telemetría. Pasaron las 28 pruebas focales y ExDoc estricto. Jido Action también distingue resultados en los metadatos de finalización. [Telemetría de Jido Action](https://jido-action.hexdocs.pm/configuration.html#telemetry-integration)

**2026-11-20 — latencia tras la pérdida de una tarea.** Con el timeout por defecto, el evento y la telemetría atribuían 30 000 ms tanto a un corte por deadline de 200 ms como a una caída inmediata. Ahora el lote informó de 200 ms y menos de 1 ms, respectivamente, con `duration_measured: false`. Un error explícito conservó la medición individual y un efecto confirmado antes de la caída del hook conservó el éxito. La regresión comprueba también el evento del Server. Pasaron 115 pruebas focales en Elixir 1.20.0, cinco en 1.18.4 y ExDoc estricto. Como referencia, Jido Action usa spans para la duración de sus acciones. [Telemetría de Jido Action](https://jido-action.hexdocs.pm/configuration.html#telemetry-integration)

**2026-11-20 — plazo de herramientas que esperan una plaza paralela.** Con un scheduler y un deadline de 400 ms, la segunda llamada llegó a emitir su recibo 114 ms después del plazo. Ahora empieza con los 188 ms restantes, se corta con `{:exit, :timeout}` y queda `:unknown`. Se conserva el recibo de la primera y el modelo recibe una sola petición. Se mantiene el límite de concurrencia y se recalcula el plazo en cada tarea. Pasaron 166 pruebas focales en Elixir 1.20.0, la regresión con 24 schedulers, 12 pruebas de controles de ejecución en Elixir 1.18.4 y ExDoc estricto.

**2026-11-20 — opciones de construcción del asesor.** Ante tres preguntas válidas, `max_use: 1`, dos valores de `:max_uses` o una clave string dejaban pasar tres consultas. Ahora las tres configuraciones fallan al construir la herramienta y el asesor recibe cero peticiones. Con `Keyword.merge/2` para sustituir el cupo por uno, el mismo guion hizo una consulta. Con los valores por defecto hizo tres. La matriz pasó en Elixir 1.18.4 y 1.20.0, junto con 32 pruebas de validadores en 1.18.4 y 55 de validadores y límites compartidos en 1.20.0.

**2026-11-20 — cupo del asesor en llamadas paralelas.** Con `max_uses: 1`, dos preguntas válidas en una respuesta generaron una consulta. Una llamada inválida seguida de una válida en la misma respuesta generó cero consultas, y el aviso de límite contó en el paso siguiente. Al emitir la pregunta corregida en un paso separado tras el único intento inválido, sí hubo una consulta. Cinco escenarios offline coincidieron en Elixir 1.18.4 y 1.20.0. Se documenta la reserva por orden y se difiere reconstruir las plazas por ID sobre historiales importados. La API Messages de Anthropic también ofrece un máximo de consultas por turno. [Advisor tool](https://platform.claude.com/docs/en/agents-and-tools/tool-use/advisor-tool)

**2026-11-20 — evidencia de ejecución en historiales antiguos.** En v1.2.0 (`ab2360e`), dos llamadas permitidas y dos denegadas generaron retornos JSON idénticos al elegir el mismo contenido, con dos y cero invocaciones respectivamente. Al importarlos, la receta de Eval para dos éxitos aprobó ambos y una nueva serialización escribió `"succeeded"` en los cuatro retornos. Con el productor actual, la misma receta aprobó los éxitos y rechazó las denegaciones y los errores de validación. La guía indica cuándo acudir al recibo de la aplicación. [Comprobar que terminó una herramienta](../../guides/testing.md#check-that-a-tool-completed)

**2026-11-20 — recuperación de un stream durable interrumpido.** Tras confirmar una herramienta y consumir solo el primer delta de la siguiente petición, el registro ETS seguía en `:executing`. Recuperar el lease vencido lo dejó en `:uncertain`. Aplicar el recibo de la herramienta al efecto de modelo devolvió `:invalid_reconciliation` y conservó la revisión. Con la respuesta completa y el estado del modelo registrados por el adaptador de prueba, `reconcile_model/5` dejó el registro listo. En Elixir 1.18.4 y 1.20.0, `resume_stream/3` entregó el texto completo y terminó con dos peticiones y un único recibo. [Guía de recuperación](../../guides/durability-and-approvals.md#reconcile-an-effect)

**2026-11-20 — comparar suites de Eval en CI.** Al renombrar el único caso, `Report.compare/2` devolvió un delta común `nil`. La comparación `nil >= 0.0` aprobaba. La aserción de la guía exige un número y rechazó tanto las suites disjuntas como un retroceso de −1. Aceptó un empate y una mejora. Con dos cambios opuestos, el promedio fue cero y `regressed` identificó el caso que pasó de 1 a 0. Se ejecutó el bloque literal en los cinco escenarios con targets locales. [Guía de comparación](../../guides/testing.md#compare-runs-when-the-suite-changes)

**2026-11-20 — opciones del constructor de delegación.** Con `prompt_key: "question"`, la herramienta publicaba `"prompt"` como campo obligatorio y rechazaba la llamada prevista. Ahora el host recibe `ArgumentError` al construirla. Las claves duplicadas también fallan antes de generar el descriptor durable. En Elixir 1.18.4 y 1.20.0, combinar las opciones con `Keyword.merge/2` publicó el campo `"question"` y la delegación completó en tres peticiones. Al sustituir el plazo por uno vencido hubo una sola petición del padre. En 1.20.0 pasaron 72 pruebas de coordinación, límites compartidos y continuaciones. Jido Action valida su configuración al declarar la acción y el SDK de agentes de OpenAI expone parámetros explícitos en `Agent.as_tool`. En ExAgent bastó validar las claves ya consumidas. [Jido Action 2.4.0](https://github.com/agentjido/jido_action/blob/v2.4.0/lib/jido_action.ex#L346-L357) · [Agent.as_tool](https://openai.github.io/openai-agents-python/ref/agent/#agents.agent.Agent.as_tool)

**2026-11-20 — suite offline integrada.** En Elixir 1.18.4/OTP 28 y 1.20.0/OTP 29 pasaron 2673 pruebas por versión, con cero fallos y 33 exclusiones de PostgreSQL e integración en cada una. Las dos ejecuciones usaron directorios de proyecto independientes.

**2026-11-20 — ejemplo de salida Ecto para agentes.** El bloque de la skill `exagent-run-agent` fallaba al compilar como script porque expandía un struct definido en el mismo bloque. Con el resultado ilustrado en un comentario, el bloque literal devolvió un `%MyApp.Extract{}` validado por el changeset en Elixir 1.18.4 y 1.20.0.

**2026-11-20 — delegación ordinaria y durable tras un efecto.** Ante la misma excepción del modelo después de guardar un recibo, la herramienta ordinaria propagó `:model_request_failed` al padre. Con una continuación ETS, el padre recibió `:execution_uncertain` y el registro conservó el efecto confirmado. Hubo un solo recibo en cada ejecución. La [guía de coordinación](../../guides/coordination.md#delegate-inside-the-parents-scope) indica cómo localizar la evidencia durable.

**2026-11-20 — verificación desde el paquete instalado.** En Elixir 1.18.4/OTP 28 y 1.20.0/OTP 29 pasaron los 64 casos del manifiesto del TAR local `54d4584d0aa6` (ocho por combinación de versión y perfil de OpenTelemetry). Los hosts compilaron los 161 módulos desde el TAR con los locks y las fuentes de dependencias ya disponibles. Con dos niveles de delegación, el padre conservó la causa del fallo del especialista y contó cuatro peticiones, tres llamadas a herramientas y un único recibo. El Server conservó las porciones de 200 bytes en los prompts en cola y los resultados de herramientas, con cero búferes de origen de 2 MiB tras recoger basura. En cada versión pasaron las 21 pruebas de documentación sobre el README y las guías extraídos. Tras precisar la guía de delegación, el TAR solo cambió en esa guía y el roadmap. Sus 17 guías Markdown contienen 119 enlaces locales con archivo de destino en el paquete.

**2026-11-20 — causa de fallo de una delegación.** Un hijo que guardaba un recibo y fallaba en el validador dejaba al padre un error de tamaño por la parcial anidada. Ahora el padre y el retorno de la herramienta conservan la causa `{:output_validation_failed, :review_unavailable}`, con tres peticiones, dos llamadas a herramientas y un efecto. Una causa envuelta de 4096 bytes se conservó y una de 4097 activó la omisión. Pasaron 170 pruebas offline de coordinación, contabilidad, retención y ejecución. [Guía de delegación](../../guides/coordination.md)

**2026-11-20 — precarga de archivos de memoria omitidos (diferido).** Con 24 archivos en ETS y un presupuesto de 256 bytes, `Memory.preload/3` formateó los 24 contenidos aunque solo mostró el listado. La mediana de 11 precargas fue de 209 µs con 96 KiB de notas y de 5,94 ms con 6 MiB sembrados por el host. Se difiere el descarte temprano hasta que haya un coste apreciable para un consumidor o se revise el renderizado por otro motivo. El tamaño final debe comprobarse tras escapar el texto: una entrada de 52 bytes necesitó un presupuesto de 54 para mostrarse.

**2026-11-20 — prompts en cola e historial del Server.** Con dos campos de 200 bytes extraídos por Jason de documentos de más de 2 MiB, el Server retenía ambos documentos mientras los prompts esperaban y después de completar los turnos. Ahora retiene cero documentos de origen en ambas fases. La cola siguió contabilizando 836 bytes para texto directo y 912 para listas de partes. En un chat con un archivo, el nombre y los datos conservaron sus 160 y 320 bytes, respectivamente. Pasaron 133 pruebas offline de Server, concurrencia, continuaciones, prompts multimodales y retención.

**2026-11-20 — retención de porciones binarias devueltas por herramientas.** Cuatro lecturas de 200 bytes dejaban vivos cuatro búferes de 2 MiB en el proceso del Server después de recoger basura. Con la copia de la porción al conservar un contenido binario directo, el Server mantuvo los mismos cuatro valores y cero búferes de origen, tanto con `OutputLimit` a 256 bytes como sin él. El historial siguió midiendo 5060 bytes en formato externo Erlang. Pasaron las 110 pruebas de retención, evidencia y recorte. [Binarios compartidos en OTP](https://www.erlang.org/doc/apps/stdlib/binary.html#referenced_byte_size/1)

**2026-11-20 — comodines en nombres de herramientas.** Con denegación por defecto, la regla `read_?` permitió una invocación de `read_a`. Las herramientas `read_é` y `read_水` recibieron `:denied` con cero invocaciones. La regla literal `read_é` permitió una lectura. La referencia de `Permissions.new!/1` precisa que `?` compara un byte tanto en reglas de permiso como de denegación.

**2026-11-20 — pruebas de servicios externos en aplicaciones consumidoras.** En un proyecto creado con `mix new`, `mix test` ejecutó las dos pruebas locales, incluida la marcada con `@tag :integration`. Tras añadir la exclusión al `ExUnit.start` del host, el comando por defecto ejecutó solo la ordinaria, `--only integration` solo la etiquetada y `--include integration` ambas. La guía y la skill recogen esa configuración. [Pruebas de integraciones externas](../../guides/testing.md#test-the-external-boundary-separately)

**2026-11-20 — política de fallo del revisor de salida.** Con `on_eror: :fail`, una clave string o dos valores de `:on_error`, el agente entregaba el borrador tras dos respuestas sin veredicto. Ahora las tres configuraciones fallan al construir el validador, con cero peticiones al agente y al revisor. En el control, omitir la opción permitió entregar el borrador y `on_error: :fail` devolvió `:judge_failed`. Pasaron las 32 pruebas de validadores de salida, Judge y Advisor. [Guía de revisión de salidas](../../guides/tools-and-output.md)

**2026-11-20 — comprobar una herramienta con TestModel.** La receta de la skill pasaba con la misma respuesta final aunque la llamada se denegara o sus argumentos fueran inválidos. Al comprobar el retorno de `get_balance` con ID `balance-1` y estado `:succeeded`, el ejemplo pasó con permiso y una invocación. Tanto la denegación como el error de validación fallaron en esa aserción, con cero invocaciones. [Comprobación en la guía](../../guides/testing.md#check-that-a-tool-completed)

**2026-11-20 — herramientas declaradas desde una macro del host.** Un `__using__/1` que generaba `deftool` y `tool_plain` fallaba al compilar con variables sin definir. Las dos declaraciones conservan ahora las variables originales de la cabecera. En Elixir 1.18.4 y 1.20.0, la herramienta con contexto aplicó su guarda y terminó el run con dos peticiones y un efecto. La herramienta sin contexto devolvió 10 al recibir 5. En 1.20.0 pasaron las 34 pruebas de esquemas y macros y la suite offline completa (2668 aprobadas, 33 excluidas de PostgreSQL e integración). ExDoc generó el índice para agentes y la verificación de enlaces HTML, Markdown y EPUB terminó sin errores.

**2026-11-20 — argumentos de herramienta con tipo `byte()`.** Un callback que formaba `<<nivel>>` recibió −1 y 256 y devolvió `FF` y `00` con estado de éxito. Ahora ambos producen `:validation_error` antes de invocar el callback, igual que la anotación `0..255`. Los extremos 0 y 255 siguieron llegando una vez cada uno en Elixir 1.18.4 y 1.20.0. Pasaron 33 pruebas de esquema y herramientas. Una continuación aprobada rechazó la definición recompilada con `:continuation_tools_changed`, conservó la revisión y pudo terminar con la definición original y un único efecto. [Tipos integrados de Elixir](https://hexdocs.pm/elixir/typespecs.html#built-in-types)

**2026-11-20 — mapas tipados en salidas Ecto.** Un campo `{:map, :string}` y un elemento `{:map, :integer}` dentro de una lista publicaban `{}`: el esquema aceptaba escalares donde el changeset exigía objetos. Ahora el modelo recibe el tipo del valor de cada clave y puede devolver `null`. Se comprobó el JSON enviado por ReqLLM a un servidor HTTP local en los modos `:tool` y `:native`. Ambos devolvieron el entero y el valor nulo en una petición. Pasaron 74 pruebas focalizadas en Elixir 1.20.0 y la matriz de cast y esquema en 1.18.4. Una continuación ETS aprobada con el esquema anterior rechazó el nuevo antes del efecto y conservó su revisión. Con el esquema original completó el run con un único efecto. [Valores de claves dinámicas en JSON Schema](https://json-schema.org/understanding-json-schema/reference/object#additionalproperties)

**2026-11-20 — entrega de la notificación de un job.** Con un turno activo y otro en cola, el job terminó en `:succeeded` pero `notify_server/2` devolvió `:queue_full`. La conversación no recibió ningún evento con el ID del job hasta que el host reenvió la notificación una vez liberado el hueco. El callback de la guía registró el ID y la categoría tanto para ese rechazo como para `:delivery_unconfirmed`, sin imprimir el resultado. [Notificaciones de Jobs](../../guides/runtime-and-events.md#run-work-in-the-background)

**2026-11-20 — coste de retener resultados de Jobs.** Con un trabajo activo y la cola llena, la mediana de cinco tandas de 1000 trabajos cortos por `start/4` y `wait/3` fue de 8,9 ms con 256 resultados retenidos y 28,5 ms con 16 384 (289 mil y 1,30 millones de reducciones del almacén). La comparación incluye todo el recorrido de ambas llamadas. Se difiere sustituir `:queue.len/1` por una cuenta derivada de dos mapas hasta que un consumidor observe contención al finalizar trabajos. [Complejidad de las colas de OTP](https://www.erlang.org/doc/apps/stdlib/queue.html)

**2026-11-20 — umbral de un evaluador personalizado.** Con una puntuación de 0,75, concatenar `[threshold: 0.5]` y `[threshold: 0.9]` generaba un informe aprobado al 100 %. Ahora `Eval.evaluator/3` rechaza la configuración al construir el criterio. Un único umbral de 0,5 siguió aprobando y uno de 0,9 siguió fallando. Se verificó por API pública en Elixir 1.18.4 y 1.20.0. Pasaron las 57 pruebas de Eval y sus escenarios en 1.20.0. DeepEval también usa el umbral del criterio para decidir si una métrica personalizada pasa. [Métricas personalizadas de DeepEval](https://deepeval.com/docs/metrics-custom)

**2026-11-20 — recuperar el turno de una Session.** Al reiniciar una sesión round-robin con ETS y referencias nuevas, `Session.current/1` devolvió B y el snapshot siguió en la revisión 2. Un `handoff/2` al mismo B emitió `:session_turn_changed` y guardó la revisión 3. Usar el ID anterior A transfirió el turno a A en la revisión 4. La skill de Session distingue la lectura del turno recuperado de una transferencia deliberada.

**2026-11-20 — diagnóstico de eventos entre conversaciones.** Con dos Server del mismo namespace y `request_id: "turn-1"`, el filtro de dos campos aceptó ambos terminales después del cambio de suscripción. Al incluir `agent_id`, el mismo buzón entregó el terminal de la conversación actual, tanto con PubSub Local como con Phoenix. Las guías de diagnóstico y de integración para agentes indican los tres campos. [Ejemplo de recepción](../../guides/runtime-and-events.md#subscribe-before-asynchronous-admission)

**2026-11-20 — cierre del cliente MCP con una herramienta pendiente.** Un servidor local con el SDK de Python 2.2.0 escribió su recibo antes de que el host llamara a `Client.close/1`. El registro ETS pasaba a `:claimed` con un resultado `failed`. Ahora queda `:uncertain` con resultado `unknown`. Al apagar el cliente desde su supervisor también se conservó el motivo original del run, con una petición y un único recibo. Pasaron las 119 pruebas de MCP y la verificación de enlaces de ExDoc. [Recuperación de llamadas MCP](../../guides/mcp.md#own-failures-and-cleanup)

**2026-11-20 — salida de diagnóstico del ejemplo de streaming para agentes.** Al ejecutar el bloque de `exagent-run-agent` con TestModel y capturar stdout en StringIO, el terminal de error imprimía tanto el prompt como la instrucción privada de prueba. Ahora imprime solo `Run failed.`. En el caso de éxito, el texto y el recuento de tokens conservaron los mismos bytes.

**2026-11-20 — adopción de ReqLLM 1.31 para el presupuesto estimado.** Un cargo comunicado de 12,5 céntimos detuvo el agente con un presupuesto de cinco antes de ejecutar su herramienta. Las 262 pruebas focalizadas pasaron con Finch 0.24.0 y el harness sintético de OpenRouter completó sus 14 casos. Una continuación pausada por argumentos fragmentados se reanudó en la otra versión en ambos sentidos (1.30 y 1.31), con el mismo binding, dos POST y un efecto por ejecución. El control previo con 1.30 pasó las nueve fases de bin/check. Con 1.31 pasaron 2664 pruebas offline en cada versión (Elixir 1.18.4/OTP 28 y 1.20.0/OTP 29), con 33 exclusiones por versión. Los consumidores del TAR pasaron 64 de 64 casos. La instalación estricta terminó con código 1 en ambos entornos por los avisos de dependencias registrados. [Dependencias](dependencies-history.md#prueba-local-de-reqllm-1310--2026-11-20)

**2026-11-20 — cualificación local de ReqLLM 1.31.0.** En una copia desechable pasaron 256 de 261 pruebas sin cambios y las cinco restantes al actualizar sus expectativas de metadatos upstream. La diferencia observable para el host fue el coste que llega al presupuesto cuando el proveedor declara un cargo o un cero. Se verificaron también los efectos de herramientas con argumentos fragmentados y el número de POST ante un 503 con plazo. En esa prueba el checkout todavía conservaba 1.30. [Versiones, importes y alcance](dependencies-history.md#prueba-local-de-reqllm-1310--2026-11-20)

**2026-11-20 — historiales de casos fallidos durante la puntuación.** Con 24 fallos y un éxito, el coordinador de Eval retenía los 24 binarios de historial (6.291.528 bytes) al comenzar la puntuación. Ahora, tras la recogida de basura en el mismo punto, retiene cero de esos binarios. El evaluador del éxito recibió el dato privado completo y el informe conservó los 24 errores y peticiones, 72 tokens de entrada, 24 de salida y un subtotal de 48 céntimos. Pasaron las 56 pruebas de Eval y de sus escenarios. La medición cuenta referencias a esos historiales en el coordinador.

**2026-11-20 — decisión posterior a la reconciliación.** Con un cargo confirmado como `failed`, la reanudación entregó el fallo al modelo y acabó en `completed` tras dos peticiones y una invocación. Cancelar sobre la revisión lista dejó `cancelled` sin una segunda petición. Los cinco estados de resultado admitidos se conservaron al reanudar. Repetir la reconciliación idéntica en la revisión 8 devolvió el recibo con `replayed: true`. Cambiar el resultado, o repetir el original tras completar en la revisión 12, devolvió `:operation_conflict`. El registro conservó el recibo de la revisión 8 y el servidor solo ejecutó la herramienta una vez. [Decisión del host](../../guides/durability-and-approvals.md#reconcile-an-effect)

**2026-11-20 — reconciliar una herramienta desde su recibo externo.** Un servidor MCP escribió un recibo antes del timeout. Reanudar desde `:uncertain` devolvió `:continuation_conflict`. Un actor autorizado confirmó el resultado con `Continuation.reconcile/5` y obtuvo un registro `ready`. Sin límite de tiempo activo, el run completó dos peticiones de modelo, una invocación y un recibo. Con un límite activo de 30 s, la reanudación devolvió `:deadline_exceeded` y el recibo siguió siendo único. La guía y la API documentan la forma del resultado y la revisión que se puede reanudar. [Reconciliar un efecto](../../guides/durability-and-approvals.md#reconcile-an-effect)

**2026-11-20 — respuesta perdida de una herramienta MCP.** Un servidor con el SDK oficial de Python 2.2.0 escribió un recibo antes de agotar el plazo del cliente. Antes, el historial registraba `:failed` y la continuación ETS quedaba en `:claimed`. Ahora tanto el timeout como la salida del servidor con código 7 dejaron `:uncertain`, con un solo efecto remoto por llamada y resultado persistido `unknown`. Se conservó el motivo de `RunError`. Un error explícito del servidor siguió dando `:failed`. Pasaron 173 pruebas offline, incluida la pérdida de respuesta por HTTP con una única llamada en el servidor. El cambio cubre el timeout del cliente en ambos transportes y el cierre de stdio con una llamada pendiente. [Recuperación de llamadas MCP](../../guides/mcp.md#own-failures-and-cleanup)

**2026-11-20 — errores de herramientas y reintentos correctivos.** Con `max_retries: 3`, devolver un error explícito después del efecto dejó un retorno `:failed` y lanzar una excepción dejó `:unknown`. En ambos casos hubo una petición y una invocación. Devolver `{:retry, message}` antes del efecto permitió completar el run en tres peticiones y dos invocaciones con un solo efecto. La skill y la guía describen qué evidencia consultar antes de repetir la operación. [Semántica de fallo](../../guides/tools-and-output.md#decide-what-a-failure-means)

**2026-11-20 — arranque del servidor MCP desde los ejemplos.** Con Node en el `PATH` del host, la orden literal `npx` daba `:enoent` al abrir el puerto. Al resolver la ruta con `System.find_executable/1`, el mismo ejecutable terminó con código 0. Desde un consumidor del paquete, la receta con Filesystem MCP 2.4.0 instalado en local descubrió 16 herramientas y leyó el contenido exacto de un archivo temporal. Se actualizaron los cuatro ejemplos y la referencia de `:command`. Pasaron las 21 pruebas documentales y ExDoc estricto con cero errores de enlaces HTML, Markdown y EPUB.

**2026-11-20 — ping del servidor MCP por stdio.** Con el SDK oficial de Python 2.2.0, la herramienta `receipt` agotaba su espera de 400 ms al comprobar que el cliente seguía conectado. Ahora devuelve `receipt 42` en las tres llamadas consecutivas (sin ping, con ping y sin ping). Otro servidor que exige un acuse con el mismo ID que `initialize` completó el arranque y el listado de herramientas. Pasaron 129 pruebas offline, incluidas las de pings fragmentados, ID compartido con una llamada pendiente y fallo de escritura del acuse. [Ping en MCP 2024-11-05](https://modelcontextprotocol.io/specification/2024-11-05/basic/utilities/ping)

**2026-11-20 — suscripciones entre turnos de una conversación.** Con cinco turnos de streaming en PubSub Local y Phoenix.PubSub 2.3.0, suscribirse en cada envío y esperar solo el terminal dejó 85 eventos en el buzón y cinco copias de cada fragmento del último turno. Con una sola suscripción quedaron 25 eventos. Al consumir también las notificaciones intermedias, el proceso reconstruyó el texto de cada turno una vez y terminó con el buzón vacío. Con cinco envíos mediante `send_message/3`, la espera selectiva dejó 55 y 15 eventos respectivamente. La guía, la skill y el módulo PubSub documentan cuándo suscribirse. [Receta para procesos persistentes](../../guides/recipes/framework-integrations.md#liveview-events-and-reconnect)

**2026-11-20 — configuración de las comparaciones de texto en Eval.** Con la misma respuesta `"A"` y referencia `" A "`, cambiar `trim: false` por `trimm: false` hacía que `equals` y `contains` pasaran del 0 % al 100 %. Un umbral duplicado en `contains` también podía aprobar una coincidencia parcial. Ambos constructores rechazan las claves ambiguas y los valores de texto usados como booleanos antes de ejecutar el caso. Se comprobó el rechazo en Elixir 1.18.4/OTP 28 y 1.20.0/OTP 29. Una coincidencia de uno de dos términos sigue obteniendo 0,5 y pasa con un umbral explícito de 0,5. En 1.20.0 pasaron 2656 pruebas offline con la semilla 37556 y 33 exclusiones de PostgreSQL e integración. ExDoc compiló y se verificaron los enlaces HTML, Markdown y EPUB.

**2026-11-20 — segunda aprobación tras reanudar desde LiveView.** Con dos llamadas consecutivas que requerían aprobación, la primera reanudación devolvió `:paused`, dejó una aprobación pendiente y ejecutó solo la primera llamada. La vista mostraba «resume completed». Ahora muestra «resume paused» en ese punto y «resume completed» después de la segunda aprobación y el segundo efecto. Cada llamada se ejecutó una vez. Un fallo del modelo después del primer efecto conservó el aviso de recuperación. Pasaron las siete pruebas del perfil LiveView 1.2.14 con PostgreSQL 17.4. [Aprobación y reanudación](../../guides/recipes/framework-integrations.md#approval-and-resume)

**2026-11-20 — revisión corregida de LiveView en la demo y sus pruebas.** `mix hex.audit` terminó con código 1 para el lock de integración con LiveView 1.2.12 y con código 0 tras resolver 1.2.14. De sus 60 entradas solo cambió LiveView. Pasaron las siete pruebas del perfil LiveView con PostgreSQL 17.4. El resolver también eligió 1.2.14 para las dependencias declaradas por la demo de aprobaciones. Se verificó que el TAR incluye el script con `~> 1.2.14`. [Alcance de la actualización](dependencies-history.md#liveview-en-la-demo-de-aprobaciones--2026-11-20)

**2026-11-20 — actualizar la vista al cancelar o pausar un turno.** En una conversación con continuación ETS, la vista conservaba el borrador después de recibir la cancelación de su propia petición. El registro ya indicaba un resultado incierto. Al recibir ese evento, la receta vuelve a autorizar la lectura y muestra el historial de un mensaje y el estado incierto. Recibir únicamente `:run_paused` también bastó para mostrar la aprobación pendiente. El perfil LiveView pasó sus siete pruebas con PostgreSQL 17.4, incluida la cancelación desde otro proceso. Las dos pruebas de Oban corresponden a otro perfil. Hex señaló la versión 1.2.12 fijada en la aplicación de prueba de LiveView. Phoenix indica que la corrección está disponible en 1.2.14. [Aviso de Phoenix](https://github.com/phoenixframework/phoenix_live_view/security/advisories/GHSA-v4p7-3pm2-wq6c)

**2026-11-20 — observar un turno asíncrono desde la skill de Server.** Con PubSub Local y Phoenix.PubSub 2.3.0, `Server.stream/3` hizo dos peticiones al modelo de prueba, ejecutó una herramienta una vez y dejó cuatro mensajes en el historial. En ambos buses, el suscriptor previo recibió el evento terminal con el ID de la petición y el suscriptor posterior recibió cero eventos de ese turno. Pasar `[pubsub: MyApp.PubSub]` a Phoenix produjo `FunctionClauseError`; pasar el nombre registrado permitió la entrega. La skill remite a las recetas de suscripción y LiveView. Se comprobaron los enlaces en las fuentes y en el HTML y Markdown generados. [Suscripción antes del envío](../../guides/runtime-and-events.md#subscribe-before-asynchronous-admission) · [LiveView y reconexión](../../guides/recipes/framework-integrations.md#liveview-events-and-reconnect)

**2026-11-20 — recuperar el propietario de una conversación supervisada.** Tras un chat confirmado en ETS y la caída del Server, el supervisor arrancó otro PID y restauró dos mensajes. Al repetir el arranque con el mismo `agent_id` se crearon dos escritores. Ambos chats dieron éxito y el snapshot final perdió el turno del primero. Con un nombre registrado por `{namespace, agent_id}`, el segundo arranque devolvió `{:error, {:already_started, pid}}`, la conversación conservó los cuatro mensajes y `stop_agent/1` retiró al hijo. Dos namespaces pudieron usar el mismo ID en el nodo. Se corrigieron la guía, el moduledoc y la skill para usar el registro OTP del host. Pasaron 21 pruebas documentales y la comprobación de enlaces HTML, Markdown y EPUB. [Registro de la conversación](../../guides/runtime-and-events.md#start-a-conversation) · [Registro por ID en Jido](https://jido.hexdocs.pm/Jido.AgentServer.html#via_tuple/2)

**2026-11-20 — confirmación del borrado de snapshots.** Un adaptador de prueba borró un snapshot en ETS y perdió la respuesta. Con namespace, el host recibía un error. Sin namespace, el mismo fallo terminaba la llamada con un `exit`. Las dos operaciones públicas de borrado ahora usan la protección que ya aplicaba el Store a las escrituras. Para agentes y sesiones, la regresión confirmó un único borrado, `{:error, {:exit, :reply_lost}}` y una lectura posterior con `:not_found`. También comprobó el rechazo de un acuse mal formado y la propagación del error declarado por el adaptador. Pasaron 54 pruebas offline de almacenamiento, continuaciones, namespaces y persistencia de sesión. [Contrato de borrado comparable en Jido](https://jido.hexdocs.pm/Jido.Storage.ETS.html#delete_checkpoint/2)

**2026-11-20 — listado de snapshots por namespace en PostgreSQL.** Con ocho snapshots propios, 24 ajenos de 64 KiB y uno sin namespace, listar los ocho propios pasó de nueve consultas y 1.601.530 bytes de contenido entregados al Repo a una consulta y 5.616 bytes. La mediana de 11 llamadas locales en PostgreSQL 17.4 pasó de 13,755 ms a 0,879 ms. La consulta filtra por prefijo literal y el adaptador comprueba el namespace exacto y el ID del snapshot antes de devolverlo. La regresión incluye dos namespaces con Unicode y un guion bajo en uno de sus prefijos codificados, además de una fila cuyo contenido lleva otro ID. Pasaron las 11 pruebas seleccionadas de PostgreSQL y 36 pruebas offline de almacenamiento y namespaces. La medición cubre las filas transferidas al Repo. El coste de recorrer la tabla depende del plan de PostgreSQL.

**2026-11-20 — confirmación de snapshots en un almacén propio.** Con Redis 8.0.5 y Redix 1.10.0 por socket local, el antiguo ejemplo guardaba el turno pero devolvía `{:ok, "OK"}` al Server. La revisión quedaba sin confirmar. El listado vacío y el borrado simulado también ocultaban datos aún presentes. La skill muestra las dos operaciones verificadas y remite al contrato para implementar las restantes. Con el nuevo fragmento, un rechazo real de escritura bloqueó el siguiente turno. Tras reparar el almacén, `Server.checkpoint/1` confirmó la revisión 1 y el Server recuperó cuatro mensajes al reiniciar, con dos peticiones y un efecto en total. Dos namespaces conservaron historiales distintos con el mismo ID. Pasaron las 21 pruebas documentales y la comprobación de enlaces en HTML, Markdown y EPUB. Esta prueba cubre los callbacks de snapshot del ejemplo. [Contrato de confirmación](../../guides/durability-and-approvals.md#handle-a-failed-save)

**2026-11-20 — presupuesto de una llamada auxiliar.** Con un precio de 1 céntimo por petición del padre, 17 por la del hijo y un límite de 10, una herramienta que ejecutaba un `ExAgent.run/3` independiente y devolvía su uso terminó en modo estimado con dos peticiones del padre, una del hijo y un subtotal de 2 en el padre. En modo estricto dio `:cost_unknown` después de la llamada auxiliar. Con `delegation_tool/2`, ambos modos detuvieron el run al contabilizar 18 céntimos, tras una petición de cada agente. La guía de presupuestos remite al mecanismo de delegación.

**2026-11-20 — suelo de IDNA en instalaciones consumidoras.** Hex señaló la versión 7.1.0 del TAR anterior. Con JSV 0.28.x y el requisito opcional de IDNA 8.x, un host sin lock resolvió JSV 0.28.0 e IDNA 8.0.0 y otro que fijaba IDNA 7.x fue rechazado. El lock del checkout solo cambió en esas dos dependencias. `mix hex.audit` salió limpio en el checkout y el consumidor. Pasaron los ocho casos del perfil base del TAR. En otra aplicación con Jido Action 2.3.2, la herramienta devolvió 5,0 al sumar 2,0 y 3,0 y rechazó un argumento de texto antes de ejecutar la acción. Se verificó el diagnóstico de propiedad adicional con `Tool.validate_args/2`. En Elixir 1.18.4/OTP 28 y 1.20.0/OTP 29 pasaron 2654 pruebas offline por versión con la semilla 37556. Las 32 exclusiones de cada suite corresponden a PostgreSQL y proveedores reales. [Compatibilidad y aviso de seguridad](dependencies-history.md#actualización-de-idna--2026-11-20)

**2026-11-20 — descubrimiento por agentes desde una aplicación Mix.** En un host desechable con UsageRules 1.3.1, `mix usage_rules.list exagent` reconocía la dependencia pero no encontraba reglas en el TAR anterior. Al empaquetar `usage-rules.md`, el inventario pasó de 210 a 211 archivos. `mix usage_rules.sync` insertó las reglas en el `AGENTS.md` del host y una segunda sincronización produjo bytes idénticos. Se verificaron ambas rutas documentales contra el contenido del TAR. La integración es opcional para el consumidor. [Convención de UsageRules](https://hexdocs.pm/usage_rules/readme.html) · [Reglas de Jido](https://github.com/agentjido/jido/blob/main/usage-rules.md)

**2026-11-20 — diagnóstico del modelo de pruebas.** Al agotar un guion de una sola herramienta, tanto `run` como `run_stream` conservan dos peticiones y un efecto. El error identifica la petición 2. Un callback que devuelve un valor incompatible en la primera petición obtiene un diagnóstico distinto que omite ese valor. Se comprobaron también el guion inicialmente vacío, la etiqueta fija y una excepción del callback. La skill de pruebas explica cómo continuar con el cursor de `result.model`. Pasaron 86 pruebas offline de agente, Eval y Fallback y las 21 documentales. [Expectativas ordenadas en Req.Test](https://req.hexdocs.pm/Req.Test.html#expect/3)

**2026-11-20 — instalación y resultados para integradores.** Las seis skills del repositorio remiten a la instalación de la guía. Cuatro apuntaban a 1.x y la de ejecución aún describía la aprobación persistida como pendiente. La guía inicial y el mapa para agentes distinguen éxito, pausa y fallo. Se ejecutaron las tres ramas del ejemplo con resultados reales. La pausa conservó su referencia y registró cero efectos. En la receta de cola, aprobar y reanudar produjo un único efecto. Pasaron las 21 pruebas documentales, ExDoc con avisos como errores y la comprobación de enlaces de 126 páginas HTML, 124 Markdown y 124 EPUB. `llms.txt` enlaza al mapa actualizado.

**2026-11-20 — subtotal de coste comunicado por un modelo compuesto.** Con un límite de 10 céntimos, una respuesta con 11 céntimos de coste conocido y otra parte sin precio permitía ejecutar una herramienta y admitir la segunda petición. Al conservar el subtotal cualificado en la operación, la misma respuesta detiene la ejecución con una petición y cero efectos. Con límite 12 se completa en dos peticiones y un efecto, y el total sigue siendo desconocido. Se verificaron modo normal, streaming, límite exacto en una continuación ETS, subtotal cero y precedencia del estimador del host. Pasaron 358 pruebas offline en Elixir 1.20.0/OTP 29 y las 23 de ExecutionScope en 1.18.4/OTP 28. La prueba usa un adaptador local que combina informes de uso. [Límites de uso en Pydantic AI](https://pydantic.dev/docs/ai/api/pydantic-ai/usage/#usagelimits)

**2026-11-20 — compatibilidad de historial en Fallback.** Al anidar dos grupos, un respaldo lento agotaba el plazo de 100 ms aunque el primario ya hubiera aceptado el historial. Ahora la comprobación termina en el primer candidato compatible. Si todos rechazan, devuelve el primer error. En la prueba normal y en streaming se llamó una vez al primario y se omitió la comprobación del respaldo. Una ejecución con continuación ETS quedó completada con una petición. Con cuatro adaptadores ReqLLM y un historial de 200 mensajes, la mediana de 21 comprobaciones locales pasó de 4,27 a 1,05 ms, sin tráfico HTTP. Pasaron 65 pruebas offline de Fallback y continuaciones en Elixir 1.20.0/OTP 29. [Orden de los respaldos en LangChain](https://reference.langchain.com/javascript/langchain-core/runnables/RunnableWithFallbacks)

**2026-11-20 — correlación de eventos al cambiar de conversación.** En dos conversaciones del mismo espacio con `request_id: "turn-1"`, el ejemplo de la guía devolvía la respuesta de la conversación anterior: el evento ya estaba en el buzón al cancelar la suscripción. Al comparar también `agent_id`, el mismo ejemplo devolvió la respuesta actual y dejó el evento anterior en el buzón. Se comprobó con dos Server, modelo de prueba, PubSub Local y Phoenix PubSub 2.2.0. Pasaron los 21 casos del verificador de documentación.

**2026-11-20 — diagnóstico de ediciones ambiguas en memoria.** Con un heap de 500.000 palabras y archivos de unos 400 KB sembrados por el host, `Memory.tool/2` perdía el proceso al buscar 200.000 coincidencias o dos coincidencias tras 200.000 saltos de línea. Ahora devuelve el recuento y las ubicaciones con el mismo heap y conserva la versión y el contenido. El recorrido guarda hasta diez posiciones y cuenta los saltos entre ellas. Los 4719 resultados comparados antes y después coincidieron, incluidos solapes, Unicode y texto multilínea. Pasaron las 35 pruebas de memoria en Elixir 1.18.4/OTP 28 y 1.20.0/OTP 29. La medición cubre `str_replace` en archivos del host por encima del límite predeterminado de 32 KB. La inserción sigue dividiendo el archivo en líneas para reescribirlo.

**2026-11-20 — consultas exactas en Tool.Search.** Con las 16 herramientas de Filesystem MCP 2.4.0 y un modelo de prueba, `read_text_file,write_file` ofreció ambas en la petición siguiente. Al copiar `select:read_text_file,write_file` solo se ofreció la segunda. Con `select:missing_file` se ofrecieron dos coincidencias por palabra y `dry_run` encontró `edit_file` por su argumento. En cada caso se ejecutó únicamente la búsqueda. La guía muestra la consulta portable. Se difiere interpretar el prefijo hasta que un consumidor de ExAgent necesite esa sintaxis. [Ejemplo de consulta importada de Claude Code](https://github.com/anthropics/claude-code/issues/79621)

**2026-11-20 — plazo de espera de trabajos locales.** Con una espera de un segundo y 5,25 s en el buzón del almacén, `Jobs.wait/3` agotaba la llamada a los 6 s y `wait_job` devolvía `unknown`. Al descontar la cola del plazo nominal, la llamada devolvió `running` a los 5,253 s. En Elixir 1.18.4 y 1.20.0 la herramienta recibió el estado, el trabajo terminó y se entregó una notificación. Se reutiliza el plazo monotónico que ya envía el cliente local. Las esperas entre nodos usan una duración relativa porque sus relojes son independientes. Pasaron 53 pruebas offline de Jobs y Server en 1.20.0/OTP 29 y las 37 de Jobs en 1.18.4/OTP 28. Jido AI también expone un plazo de espera por petición. [Jido.AI.Request.await](https://jido-ai.hexdocs.pm/Jido.AI.Request.html#await/2)

**2026-11-20 — instalación del TAR en ocho aplicaciones consumidoras.** Se verificó el TAR de 210 archivos con SHA-256 `1f863c99fed6b86a7fcd5a47422669bc537bfdc5fc550c841c47cb23326920fa` en los perfiles `none`, `api`, `sdk` y `exporter`, con resolución de dependencias sin lock de entrada. En Elixir 1.18.4/OTP 28 y 1.20.4/OTP 29, cada perfil pasó los ocho casos del manifiesto, incluido C7 (64 resultados, cero omisiones o exclusiones). El control estricto terminó con código 1 en ambas versiones por avisos de TOML 0.7.0. En 1.20.4 también se registraron avisos de WebSockex 0.5.1 y, en el perfil exporter, de gproc 1.2.0. La [guía de verificación](verification-history.md#consumidores-de-bytes-del-paquete) recoge el recuento vigente.

**2026-11-20 — persistencia del TAR en PostgreSQL 17.4.** Con el TAR de SHA-256 `1f863c99fed6b86a7fcd5a47422669bc537bfdc5fc550c841c47cb23326920fa`, Elixir 1.20.0/OTP 29 y clústeres locales desechables pasaron las 10 pruebas `:postgres` y las 14 fases de aceptación. Tras perderse la respuesta de un COMMIT, repetir el comando devolvió el recibo en la revisión 1. De dos VM que intentaron reanudar la misma ejecución, una llegó a completarla. SQL observó dos peticiones y un único efecto. Tras una caída con un efecto ya ejecutado, la recuperación dejó el resultado incierto. La restauración conservó los bytes de cinco registros y dos efectos. Las 22 pruebas de proveedor real siguen fuera de esta verificación.

**2026-11-20 — verificación integrada en dos versiones de Elixir.** La primera ejecución simultánea sobre un único checkout perdió el archivo de efectos de una prueba de aprobación. Un caso mínimo confirmó que ExUnit recreaba el mismo directorio temporal para ambas suites. Con copias independientes de las mismas fuentes pasaron 2648 pruebas en Elixir 1.18.4/OTP 28 y otras 2648 en 1.20.0/OTP 29 (semilla 37556, 32 exclusiones de PostgreSQL y proveedores en cada versión). Las nueve fases de `bin/check` terminaron con código cero. El verificador de enlaces encontró cero errores en 126 páginas HTML, 124 Markdown y 124 EPUB. SHA-256 del TAR local anterior a esta anotación: `1f863c99fed6b86a7fcd5a47422669bc537bfdc5fc550c841c47cb23326920fa`. [Ejecución local de la matriz](verification-history.md#gates-de-harness-y-ci-tras-la-auditoría)

**2026-11-19 — cobertura visible en la consola de Eval.** Al quitar una referencia entre dos casos con dos intentos, la misma respuesta pasó del 50 % al 100 % en `capital`. El informe indica ahora dos evaluaciones omitidas, o cuatro si faltan ambas referencias. El criterio auxiliar puntuó siempre. La salida de los controles sin abstenciones coincidió byte a byte, incluido un fallo del target. Pasaron las 54 pruebas offline de Eval en Elixir 1.18.4/OTP 28 y 1.20.0/OTP 29. LangSmith también permite examinar por separado cada criterio al comparar experimentos. [Comparaciones en LangSmith](https://docs.langchain.com/langsmith/compare-experiment-results)

**2026-11-19 — listas no vacías en herramientas.** En `ExAgent.run/3`, una herramienta con `nonempty_list(pos_integer()) | nil` ejecutaba el callback en cinco de cinco casos. Con `minItems: 1` y el tipo de elemento publicado, `[]`, una cadena y `[0]` dieron `:validation_error` antes del callback. Solo `[3]` y `nil` llegaron al cuerpo. Se verificaron las cuatro notaciones en las dos versiones de Elixir. Pasaron 70 pruebas offline en 1.20.0/OTP 29 y 33 en 1.18.4/OTP 28.

**2026-11-19 — última página de un archivo de memoria.** En ETS, la vista completa de 1.200 líneas superó el límite de retorno de 8.192 bytes del run. Pedir `[1198, 1222]` ahora devuelve las tres líneas restantes, con sus números originales. En el modelo de prueba, el turno pasó de tres peticiones a dos al evitar la corrección del extremo final. El SDK de Anthropic también recorta la última página al leer un archivo. Se documenta el comportamiento en la API y la guía, conservando la definición de herramienta que identifica a las continuaciones. Pasaron 71 pruebas de memoria, salida y retención en Elixir 1.20.0 y las 34 de memoria en 1.18.4. [Lectura de archivos en el SDK de Anthropic](https://github.com/anthropics/anthropic-sdk-python/blob/main/src/anthropic/lib/tools/_beta_builtin_memory_tool.py)

**2026-11-19 — valores predeterminados en salidas Ecto.** Al omitir una moneda con valor inicial EUR y declarada en `validate_required`, el modelo de prueba terminó en una petición en modo herramienta y necesitó dos en nativo. La guía conserva el contrato de presencia elegido por el host. Con la moneda opcional y el ajuste de `null` tras el cast, omisión, `null` y USD produjeron EUR, EUR y USD en una petición por caso y modo. Pydantic también distingue la presencia de la clave de la aceptación de un nulo. [Campos obligatorios, opcionales y nulos en Pydantic](https://pydantic.dev/docs/validation/latest/get-started/migration/#required-optional-and-nullable-fields)

**2026-11-19 — entrega del resultado de Jobs al Server.** Al morir el proceso que esperaba, el job terminó y conservó su resultado. Con el Server suspendido, el acuse venció y el error anterior contenía el resultado completo. Ahora devuelve `:delivery_unconfirmed`. Al reanudar el Server, el evento terminal llevó el ID del job. Una cola llena devolvió `:queue_full`; dos envíos admitidos del mismo job produjeron dos `run_id` distintos. En el control de `:noproc`, el destinatario llegó a recibir el mensaje antes de salir con ese motivo. Pasaron 60 pruebas offline de Jobs, Server, límites y eventos. Jido AI también permite que el emisor elija un identificador para correlacionar la petición. [Jido.AI.Request](https://jido-ai.hexdocs.pm/Jido.AI.Request.html#create_and_send/3)

**2026-11-19 — criterios de recuento de herramientas en Eval.** Con el mismo historial, cambiar `times: 0` por `time: 0` hacía que una llamada a `publish` pasara del 0 % al 100 % en `Report.compare/2`. Reordenar los casos mantuvo el delta en cero. Tras validar el constructor, cinco configuraciones inválidas ejecutaron cero targets y cero herramientas. Con una llamada real del modelo de prueba, los criterios de una y cero llamadas dieron aprobado y fallo respectivamente. Las 49 pruebas offline de Eval pasaron en Elixir 1.18.4/OTP 28 y 1.20.0/OTP 29.

**2026-11-19 — verificación integrada del Server.** La suite offline de Elixir 1.20.0/OTP 29 completó 2643 pruebas con cero fallos y 32 exclusiones de PostgreSQL e integración con proveedores (semilla 245675, `--warnings-as-errors`). ExDoc generó la referencia de `Server.abort_run/2` y el verificador encontró cero errores de enlaces en 126 páginas HTML, 124 Markdown y 124 EPUB.

Tras reiniciar el Server con ETS, cancelar por el ID original mientras esperaba aprobación conservó la revisión 6. Al aprobar y reanudar, el mismo ID permitió cancelar la herramienta en curso. Su proceso terminó tras un único inicio y el registro quedó en `:uncertain` en la revisión 10. Un segundo intento conservó esa revisión.

En Elixir 1.18.4/OTP 28 y 1.20.0/OTP 29, ReqLLM recibió un delta SSE de A. Tras `abort_run/2`, el servidor HTTP local observó el cierre de esa conexión. B salió de la cola con el mismo `request_id` y terminó pese a una segunda cancelación dirigida a A. Hubo dos POST por ejecución. Pasaron además 98 pruebas de Server en 1.18.4. La comprobación del socket se limita al transporte local. Jido AI 2.4.0 también admite un identificador en la señal de cancelación y documenta que el proveedor puede terminar la petición. [Cancelación en Jido AI](https://hex.pm/packages/jido_ai/2.4.0/files/lib/jido_ai/agent.ex)

**2026-11-19 — cancelación del turno mostrado por la interfaz.** Invocar dos veces el callback de la receta anterior canceló A y después B, que acababa de salir de la cola. Tras ligar el botón al `run_id`, repetir la cancelación de A devolvió `:run_not_active` y B terminó, incluso compartiendo ambos el `request_id`. Una continuación pausada conservó su registro ETS. Pasaron 98 pruebas offline de Server y 21 de documentación. El SDK de Agents también vincula la cancelación al resultado de una ejecución en streaming. [Cancelación en Agents SDK](https://openai.github.io/openai-agents-python/results/)

**2026-11-19 — admisión del identificador de petición del Server.** Una referencia BEAM permitía ejecutar la herramienta en memoria y dejaba el evento terminal sin representación JSON. En modo durable bloqueaba el Server. Con la validación común de UTF-8, ambos modos rechazaron cinco IDs inválidos con cero efectos y quedaron en `:idle`. Un ID de 512 bytes, `注文-7` y los IDs autogenerados se conservaron al serializar los eventos. Pasaron 97 pruebas offline de Server, continuaciones, límites y PubSub.

**2026-11-19 — catálogo de eventos contrastado con sus emisores.** El catálogo de PubSub retira tres tipos sin productor, incorpora la pausa y la reanudación de Session y sitúa la solicitud de aprobación en `:run`. En un turno con compactación, el modelo recibió el resumen y `:run_finished` comunicó 7 tokens de entrada y 2 de salida, iguales a `Server.usage/1`. Session emitió ambas transiciones. La compilación estricta y ExDoc pasaron, y el HTML mostró 11 tipos de run, 3 de Server y 8 de Session.

**2026-11-19 — peticiones en cola por PubSub.** Con A en el modelo, un suscriptor recibió un aviso para B al final de la cola y otro para C al principio. D recibió `:queue_full`. Los terminales llegaron en orden A, C, B. El payload publicado contiene sólo la posición de inserción. Pasaron 96 pruebas offline de Server, PubSub, secuencia de eventos, límites y persistencia. Pi publica las colas completas de steering y seguimiento en su evento de actualización. [Eventos de cola de Pi](https://github.com/earendil-works/pi-mono/blob/main/packages/coding-agent/docs/json.md#queue-and-state-events)

**2026-11-19 — persistencia en eventos terminales del Server.** En ETS, los eventos de éxito, pausa, rechazo previo al escritor y fallo de herramienta coincidieron con la salud al terminar el intento. Al abortar una petición en curso, el evento y el registro indicaron la revisión 4 y el Server quedó bloqueado para recuperación. Con dos turnos, el evento del primero indicó `:idle` mientras una consulta posterior ya veía el segundo en `:running`. Pasaron 97 pruebas offline de Server, continuaciones, secuencia de eventos, checkpoints y observabilidad.

**2026-11-19 — vista del Server tras una reanudación rechazada.** Con ETS, el registro aprobado seguía en la revisión 7, pero el Server mostraba un mensaje adicional, cero tokens y una referencia vacía. Dos errores de configuración, tanto en modo normal como en streaming, conservaron tras el ajuste los dos mensajes, tres tokens de entrada, la revisión 7 y una petición en cola. El evento `run_failed` identificó la misma revisión. La reanudación válida posterior ejecutó la herramienta una vez. Pasaron 83 pruebas offline de Server, continuaciones, checkpoints y observabilidad.

**2026-11-19 — fallo de un turno nuevo antes de escribir la continuación.** Dos errores de configuración con cero peticiones y cero herramientas dejaban bloqueado el Server. Ahora conserva historia, uso y registro confirmado, incluso tras un turno completado. En una prueba de streaming, un fallo al guardar la configuración del modelo emitió `run_failed` y el turno en cola terminó con un solo efecto. Un fallo con registro `claimed` y una reanudación rechazada conservaron el bloqueo. Pasaron 92 pruebas offline de Server, continuaciones y checkpoints.

**2026-11-19 — admisión de prompts en Server.** Con una plaza disponible, un `steer` mal formado recibía un ID y el envío válido posterior encontraba la cola llena. En un Server durable sobre ETS, `chat(nil)` dejaba el estado en `:blocked` sin registro. Tras el cambio, el turno en curso terminó, se admitió el envío válido y el Server durable permaneció en `:idle` hasta completar su primer chat válido en una petición. Pasaron 71 pruebas offline de Server, continuaciones y prompts.

**2026-11-19 — admisión del historial en run y Server.** Una respuesta con una parte del rol equivocado llegó a ejecutar una herramienta. Un historial de mapas también podía sustituir la conversación confirmada al caer el worker. Ahora run, resume y sus streams rechazan los mapas antes de consultar al modelo o crear un registro ETS, y Server conserva el historial para el siguiente turno. El historial restaurado de 2.3.0 (ocho mensajes) continuó en una petición. Pasaron 170 pruebas offline de admisión, Server, continuación, retención, Eval y snapshots.

**2026-11-19 — suite integrada tras los cambios de memoria e historial.** En Elixir 1.20.0/OTP 29, la suite offline completó 2636 pruebas con cero fallos y 32 exclusiones de PostgreSQL e integración con proveedores (semilla 37556, `--warnings-as-errors`).

**2026-11-19 — reproducción de un historial de la versión publicada.** En una VM aislada, el tag 2.3.0 (`16a9484f`) produjo dos turnos con dos peticiones y una ejecución de `lookup` por turno. El checkout restauró los ocho mensajes con `Message.from_json/1`. El juez de prueba distinguió los recibos 41 y 42 aunque los turnos reutilizaban el mismo ID de llamada. En los cuatro mensajes del último turno, `Eval.tool_called` contó una sola llamada. Con mapas de JSON fallaron ambos criterios antes de llamar al juez. En Elixir 1.18.4/OTP 28 pasaron 105 pruebas de memoria, Eval, snapshots y reproducción. ExDoc en 1.20.0 pasó con cero errores de enlaces en 126 páginas HTML, 124 Markdown y 124 EPUB.

Pydantic AI también distingue los mensajes del intento y los de la conversación, con un paso explícito para restaurar el historial JSON. En Jido, el journal puede contener tanto el mensaje como una entrada posterior que confirma su entrega. Para el recuento comprobado aquí bastan los mensajes del intento que guarda ExAgent. [Historial de Pydantic AI](https://pydantic.dev/docs/ai/core-concepts/message-history/) · [Persistencia de Jido](https://jido.hexdocs.pm/storage.html)

**2026-11-19 — historial de herramientas en Eval.** Con la misma llamada a `archive`, sustituir los structs por mapas de `Jason.decode!/1` daba una mejora aparente del 0 % al 100 %. Ahora `tool_called` y `judge` fallan al recibir esos mapas y el juez hace cero peticiones. Con `Message.from_json/1`, ambos detectaron la llamada. Pasaron 66 pruebas offline de Eval, snapshots y reproducción de historial.

**2026-11-19 — escritura de memoria sin confirmación.** Con el proceso de ETS suspendido, un `insert` venció y una lectura todavía mostró el texto anterior. Al reanudar ETS se aplicó la inserción y un reenvío manual duplicó la línea. Con el aviso nuevo, el modelo de prueba recibió la incertidumbre en la segunda petición, el run terminó y ETS aplicó una sola inserción al reanudarse. Pasaron las 39 pruebas offline de Memory y del contrato del repositorio de Store.

**2026-11-19 — opciones de `Memory.tool/2`.** En ETS, `readonly: true`, un `read_only` duplicado y una clave de texto permitían crear un archivo. El constructor ahora rechaza las tres configuraciones antes de entregar la herramienta. Pasaron las 39 pruebas offline de Memory y del contrato del repositorio de Store.

**2026-11-19 — inserciones en memoria con CRLF.** Una inserción introducía un LF aislado en un archivo CRLF y la siguiente sustitución literal fallaba. Con el ajuste, ambas ediciones se completaron en un run con ETS. Pasaron las 33 pruebas offline de Memory, incluidos los controles de archivos LF y mixtos.

**2026-11-19 — identidad del contexto de compactación.** Dos llamadas a `Summary.compact/2` sobre el mismo historial reutilizaron el texto con una sola invocación del resumidor. Se conserva la hora del contexto sintético: en una VM aislada, quitarla hizo que un resumen idéntico al último mensaje de usuario importado sin hora devolviera `:invalid_compaction_projection`. ReqLLM omite esa hora en la petición al proveedor.

**2026-11-19 — prefijo serializado de RepeatGuard.** Al omitir la hora de la nota sintética, el adaptador de prueba que comparaba el prefijo con `Message.to_json/1` completó las cuatro peticiones con tres llamadas de herramienta. Pasaron 43 pruebas offline de RepeatGuard y compactación. ReqLLM ya omitía ese campo al enviar la petición.

**2026-11-19 — reserva por retorno y OutputLimit.** Un resultado de 9.000 bytes llegó a `on_truncate` en una llamada individual. En un lote de dos se completaron ambos efectos y ninguno de los retornos cupo en su reserva. Al guardar dentro de la herramienta y devolver referencias cortas se recuperaron ambos originales.

**2026-11-19 — verificación integrada del checkout.** Tras los cambios de
salida estructurada, Eval y Search, la suite offline pasó 2634 pruebas en
Elixir 1.20.0/OTP 29 con semilla 37556. Quedaron excluidas 32 pruebas de
PostgreSQL e integración con proveedores. En Elixir 1.18.4/OTP 28 pasaron las
147 pruebas de los diez archivos seleccionados de esas áreas. El formato y
ExDoc pasaron. La comprobación de enlaces cubrió 126 páginas HTML, 124 Markdown
y 124 EPUB con cero errores en los enlaces y recursos locales.

**2026-11-19 — acentos en Tool.Search.** La búsqueda de `revisión` encuentra la descripción con el acento compuesto o descompuesto y devuelve sus bytes originales. Pasaron 20 pruebas offline de Search y OutputLimit.

**2026-11-19 — opciones de los casos de Eval.** Con la misma respuesta incorrecta,
`expectd:` dejaba a `equals` sin referencia. Otro evaluador aprobaba el texto
y `compare/2` registraba una mejora del 0 % al 100 %. El constructor rechaza la
errata, las claves repetidas y las opciones mal formadas. Pasaron 52 pruebas
offline de Eval e integración y se verificó el constructor en Elixir 1.18.4/OTP 28.

**2026-11-19 — reintento de salida nativa con la ruta JSON original.** Se
reutilizan los errores de argumentos de herramientas para conservar tanto el
diagnóstico del elemento como los de sus contenedores. El modelo de prueba
que corregía la posición indicada agotaba el reintento con la instrucción
genérica. Ahora corrigió tanto `/states/0` como `/states/1` en dos peticiones.
La prueba con ReqLLM y HTTP local verificó la ruta y la regla `enum` en la
segunda petición. Pasaron 77 pruebas offline seleccionadas.

**2026-11-19 — índices de error en arrays escalares de Ecto.** Se difiere añadir
`source` a la ruta del reintento. En un array de `Ecto.Enum`, Ecto informó del
índice 1 tanto para `["ready", "bad"]` como para `["", "ready", "bad"]` porque
el cast elimina las cadenas vacías antes de numerar. En tres runs offline con un
reintento, corregir ese índice en la salida original funcionó en el control y
agotó los reintentos con `""` y con `"   "` al sustituir el valor válido.
Reabrir cuando se pueda identificar la posición en los argumentos originales
también con el filtrado de valores vacíos que configure el changeset.

**2026-11-19 — UUID en salidas Ecto.** Los campos y elementos de array de tipo `Ecto.UUID` anuncian una cadena con formato `uuid`. Pasaron las 51 pruebas offline de OutputSchema.

**2026-11-19 — identificadores y binarios en arrays Ecto.** Los elementos
`:id`, `:binary_id` y `:binary` anuncian el mismo tipo JSON que el escalar a
cualquier profundidad. Pasaron las 49 pruebas offline de OutputSchema. Una
continuación ETS con el esquema anterior devolvió `:continuation_output_changed`
al reanudar con el nuevo, antes de ejecutar la herramienta aprobada.

**2026-11-19 — cardinalidad de mapas en salidas Ecto.** Un campo opcional
`:map` con `validate_length(is: 2)` anunció un objeto sin cotas. En la
prueba con cero a tres claves, Ecto aceptó solo el mapa de dos claves.
Tanto el esquema como el changeset aceptaron la omisión y `null`. El modelo
de prueba corrigió el mapa en la segunda petición. Se documenta la validación
local. La proyección de `minProperties` y `maxProperties` queda diferida hasta
que un consumidor necesite la restricción y se verifique que su proveedor
estricto acepta el esquema. [Cardinalidad de objetos en JSON Schema](https://json-schema.org/draft/2020-12/json-schema-validation#section-6.5)

**2026-11-19 — valores numéricos excluidos en salidas Ecto.** Un campo
opcional con `not_equal_to: 0` y `validate_exclusion(:offset, [2.5])`
anunciaba solo la segunda exclusión. El esquema reúne ambas en `not.enum`.
El validador de argumentos y el changeset coincidieron en las siete entradas,
incluidas la omisión, `null`, `0` y `0.0`. Un modelo de prueba que elegía
el primer número permitido devolvió `1.0` en una petición, frente a dos
con el esquema anterior. Pasaron las 47 pruebas offline de OutputSchema.

**2026-11-19 — procedencia del texto recortado en los revisores.** En un
caso sin herramientas, el aviso de recorte atribuía la tarea, la referencia,
la respuesta y el motivo del veredicto a un resultado de herramienta. Eval
y Judge usan ahora el aviso neutro que ya empleaba el transcript. Las dos
regresiones fallaron con el aviso anterior. Con texto multibyte, el validador
conservó ambos extremos de la respuesta en 1022 de 1024 bytes y los cinco
tipos de veredicto conservaron motivos UTF-8 válidos dentro de 2048 bytes.
Pasaron las 85 pruebas offline de Eval, validadores y OutputLimit.

**2026-11-19 — referencias de recuperación en OutputLimit.** Al devolver
una pista con la clave binaria `<<"A", 255, "B">>`, el modelo de prueba
recibió el prefijo `"A"` y recuperó otro recibo. Se descarta la pista
completa si contiene UTF-8 inválido. En el mismo flujo offline, la pista
inválida dejó la vista previa y ninguna lectura posterior. Al codificar
la clave en Base64 URL se recuperó el original con una lectura. El productor
se ejecutó una vez en ambos casos y ambos historiales se serializaron.
Pasaron las 19 pruebas de OutputLimit y Tool.Search.

**2026-11-19 — opciones de petición del Server.** Una clave de texto
`"deadline"` permitió ejecutar un chat y encolar otras dos peticiones con
el plazo ya vencido. Ahora las cinco entradas que envían o reanudan trabajo
rechazan las opciones mal formadas en el llamante. La regresión comprobó
el error incluso con un nombre de Server sin registrar y verificó que una
petición rechazada conserva el número y los bytes de la cola. Pasaron
64 pruebas offline de Server, límites de entrada, continuaciones y observabilidad.

**2026-11-19 — forma de las opciones de ejecución.** Un plazo vencido con
clave de texto permitió dos peticiones al modelo y un efecto tanto en
`run/3` como en su stream. En una reanudación aprobada, ambas variantes
pasaron de la revisión 7 a la 14. Ahora las cuatro entradas rechazan las
opciones mal formadas antes de ejecutar o de construir el stream. La
regresión conservó el registro ETS completo y la reanudación válida posterior
ejecutó el efecto una vez. La delegación ordinaria con `run_child/4` entra
por `run/3`. Pasaron las 91 pruebas focales y las 2623 de la suite offline
en Elixir 1.20.0/OTP 29 (semilla 37556, 32 exclusiones de PostgreSQL y de
integración). La regresión también pasó en Elixir 1.18.4/OTP 28. ExDoc y
la comprobación de enlaces en HTML, Markdown y EPUB terminaron sin errores.

**2026-11-19 — opciones del agente en segundo plano.** Un plazo vencido
con clave de texto permitió una petición del hijo, tanto en una lista
estática como al recibirla de la función del host. `Jobs.agent_tool/1`
valida la lista estática al construir la herramienta y la dinámica antes
de dar de alta el trabajo. La regresión observó una resolución de opciones,
`not_started`, almacén vacío y cero peticiones del hijo. Con la clave
`:deadline` válida, el trabajo registró `:deadline_exceeded`. Pasaron las
35 pruebas de Jobs y la prueba de aprobación del agente en segundo plano.

**2026-11-19 — plazos por caso en Eval.** Al pasar una marca Unix en
nanosegundos como `:evaluator_timeout`, se ejecutaron los tres targets y el
llamante terminó con `:badarg` antes de puntuar. Se adoptó el máximo de Jobs
para detectar el error al admitir la suite. La regresión comprobó cero
callbacks con plazos fuera de rango y un informe con ambos plazos en el
máximo. Pasaron las 46 pruebas offline de Eval. OTP 28 y 29 aceptaron un
temporizador de 2³² ms, por encima de la cota elegida para Eval.

**2026-11-19 — evaluar una salida nula.** Con `expected: nil` y salidas
`nil` y `"sent"`, `Eval.equals()` omitió las dos comparaciones. El criterio
explícito con `is_nil/1` puntuó ambas y solo aprobó la primera. La guía y
la API documentan la distinción, que Pydantic Evals también recoge para
`EqualsExpected` y `Equals(value=None)`. [Comparadores de Pydantic Evals](https://pydantic.dev/docs/ai/evals/evaluators/built-in/#equalsexpected)

**2026-11-19 — opciones de arranque de Jobs.** Con `max_runing: 1` se
admitieron dos trabajos simultáneos. Al repetir `max_result_bytes` con
`256` y `nil`, se retuvieron los 70 000 bytes enviados. La revisión
recomendó rechazar tanto erratas como duplicados antes de registrar el
almacén. La regresión falló con el código anterior y pasaron las 34
pruebas offline de Jobs con la validación de opciones.

**2026-11-19 — validación de resultados de herramienta.** Cuando
`after_tool_execute` devuelve exactamente el resultado recibido, se conserva
la primera validación JSON. La traza de `Tool.validate_result/2` pasó de dos
llamadas a una también con un observador. Una transformación siguió pasando
por dos validaciones y, al introducir un PID, falló tras un solo efecto.
Con `Models.Test`, un catálogo de 4500 filas (304894 bytes de JSON) y 30
ejecuciones por versión sin capabilities, la mediana del run pasó de 38,30
a 25,23 ms. Con un resultado de siete bytes fue de 0,47 y 0,46 ms.
Pasaron 163 pruebas focales offline.

**2026-11-19 — aceptación del TAR tras los cambios de admisión e historial.**
Se verificaron los 210 archivos del TAR anterior a esta anotación, SHA-256
`02a1fae9b24a4f716da9d77ac6b8aa1f29205dd072b18b2385646c2245a27998`.
Con semilla 37556 pasaron 2620 pruebas offline en Elixir 1.18.4/OTP 28
y otras 2620 en 1.20.4/OTP 29. De las 32 excluidas por versión, las 10
de PostgreSQL pasaron por separado y las 22 de proveedor real quedaron
sin ejecutar. Los consumidores `none`, `api`, `sdk` y `exporter` pasaron
ocho pruebas cada uno en ambas versiones. El control estricto salió con
código 1 por avisos de TOML 0.7.0 en ambas, de WebSockex 0.5.1 en 1.20.4
y de gproc 1.2.0 en el exportador de 1.20.4. En PostgreSQL 17.4 pasaron
las 14 fases de recuperación. Tras perderse el acuse de un COMMIT se recuperó
el recibo en la misma revisión. De dos VM que intentaron reanudar la misma
referencia, una ejecutó el efecto.

**2026-11-19 — aprobación y reanudación entre versiones.** En Elixir
1.20.0/OTP 29 y PostgreSQL 17.4 se compilaron v2.3.0 (`16a9484f`) y
el árbol actual por separado. Una VM escribió la pausa, otra aprobó y reanudó,
y una tercera leyó el registro final. Se probaron las cuatro combinaciones de
escritor y lector con `:settled`, `nil`, `":settled"`, `"nil"` y `false`.
Las 20 continuaciones llegaron a `:completed`. La auditoría SQL contó 60
peticiones al modelo local, 20 `lookup` y 20 `confirm`, con una ejecución
de cada herramienta por caso. La versión actual conservó las cadenas escritas
por v2.3.0. En sentido inverso, v2.3.0 conservó `"settled"`. Para un resultado
nulo, el modelo recibió `null` al reanudar y el último checkpoint guardó
`"nil"`. La evidencia cubre este flujo y sus entregas
observadas. La aceptación del TAR se verifica por separado.

**2026-11-19 — resultado escalar de herramienta.** El historial confundía
`:settled` con el texto literal `":settled"`. El códec guarda el átomo como
`"settled"`, igual que Jason dentro de un mapa. Tras aprobar y reanudar
en ETS, el modelo recibió ese valor y el lookup se ejecutó una sola vez.
Ambos códecs releyeron las cadenas antiguas y nuevas sin alterar sus bytes.
La huella calculada desde el átomo en memoria sí cambió. Pasaron 82 pruebas
focales offline.

**2026-11-19 — codificación del prompt.** Un byte inválido en el texto,
nombre de archivo, tipo de medio o URL permitía ejecutar una herramienta
y luego impedía serializar el historial. Con Store.ETS, el llamante
terminaba sin recibir respuesta. Ahora las cinco entradas probadas, tanto
directas como con continuación, devuelven un `RunError` antes del modelo
con cero efectos y sin registro. El control con texto Unicode y un adjunto
binario en base64 completó y conservó un historial serializable.
Pasaron 60 pruebas focales en Elixir 1.20.0/OTP 29 y las cuatro de
admisión multimodal y continuación seleccionadas en 1.18.4/OTP 28.

**2026-11-19 — admisión del prompt.** Un mapa de parte sin envolver, un
entero y `nil` llegaban al modelo de prueba y ejecutaban una herramienta.
Una lista con cola impropia lanzaba una excepción. La validación común
ahora devuelve `:invalid_prompt` en los cuatro casos. Ocho intentos
síncronos y por streaming con Store.ETS conservaron el historial previo,
con cero peticiones, cero efectos y ningún registro creado. Una entrada
válida posterior completó el run. Pasaron 59 pruebas focales en Elixir
1.20.0/OTP 29 y las tres de prompts multimodales en 1.18.4/OTP 28.

**2026-11-19 — presupuesto en las opciones de un agente individual.**
Un tope de cero en `:usage_limits` de `run/3` permitió dos peticiones y
un efecto. Tras aprobar una continuación ETS, el mismo error en `resume/3`
permitió el efecto pendiente y una petición más. Ahora ambas entradas,
los streams y `Server.chat/3` devuelven un error antes de ejecutar el
modelo o la herramienta. La revisión aprobada se pudo reanudar después.
La auditoría confirmó que el constructor público de delegación solo copia
opciones de hoja admitidas al descriptor. Pasaron 92 pruebas focales,
incluidas las de límites en el agente y la raíz de composición.
[Pydantic AI permite límites por llamada](https://ai.pydantic.dev/agent/#usage-limits).
Para añadir esa API a ExAgent queda por definir la intersección de
presupuestos y políticas de contabilidad con los del agente y del registro.

**2026-11-19 — opciones de la suite Eval.** Con `evaluator:` en singular
o dos listas `:evaluators`, «Berlin» aprobaba como capital de Francia tras
una petición y cero evaluaciones. La revisión eligió rechazar la configuración
antes de ejecutar el target. Ambos casos dieron `ArgumentError` y cero
peticiones. Con la clave correcta, la rúbrica puntuó y el caso suspendió.
Pasaron las 46 pruebas de Eval en Elixir 1.18.4/OTP 28 y 1.20.0/OTP 29.
Pydantic Evals también delimita las opciones de ejecución en la
[firma de Dataset.evaluate_sync](https://github.com/pydantic/pydantic-ai/blob/ae2e70340fb882398390ff53f4e1eb3b19ef5163/pydantic_evals/pydantic_evals/dataset.py#L422).

**2026-11-19 — atribución de reintentos en el transcript.** Intercambiar los
IDs de dos correcciones de moneda y unidades producía el mismo prompt en
`Eval.judge`. Tras un ida y vuelta por JSON, el juez de prueba distinguió
ambos casos por el número de llamada. En una salida estructurada real de
`ExAgent.run/3`, el revisor identificó la primera llamada como la corregida.
Pasaron las 76 pruebas de Eval, validadores de salida y Advisor. La distinción
entre reintento de una llamada y feedback general también figura en el
[contrato de mensajes de Pydantic AI](https://pydantic.dev/docs/ai/api/pydantic-ai/messages/#pydantic_ai.messages.RetryPromptPart).

**2026-11-19 — concurrencia de herramientas en máquinas pequeñas.** Dos
pruebas exigían cuatro llamadas simultáneas con tres schedulers disponibles.
La revisión mantuvo la cota de ejecución existente y corrigió las pruebas
para comprobar tanto el solapamiento como su límite. Las 11 pruebas de
controles pasaron con 1, 2, 3 y 4 schedulers. Con tres, la suite offline
completa pasó 2615 pruebas y excluyó 32 en Elixir 1.20.0/OTP 29
(semilla 809645). La guía explica la cota.
La prueba de `:exclusive` conserva el orden de las operaciones alrededor
de la llamada exclusiva, la misma garantía que ofrece
[`sequential=True` en Pydantic AI](https://pydantic.dev/docs/ai/tools-toolsets/tools-advanced/#parallel-tool-calls-concurrency).
Reconsiderar un límite configurable si un consumidor necesita más concurrencia
de E/S y puede acotar la memoria de las llamadas en vuelo.

**2026-11-19 — reentrega de un intento con lease vencido.** Con Store.ETS,
tres reentregas tras vencer el lease devolvieron `:host_recovery_required`
y conservaron la revisión, con una sola petición al modelo y una invocación
de la herramienta en total. La recuperación explícita permitió reanudar con
otra petición al modelo y reutilizar el resultado de la herramienta. La
cancelación explícita cerró el registro. Pasaron las 37 pruebas del módulo
de continuaciones y el ejemplo de cola.
En PostgreSQL 17.4, otra VM terminó justo después de confirmar el efecto
en SQL. Una segunda VM encontró el intento en `:executing`. Tres reentregas
tras el vencimiento conservaron el registro. La recuperación autorizada lo
dejó en `:uncertain` y la siguiente entrega pidió intervención del host.
La tabla de auditoría conservó una petición al modelo y un efecto.

**2026-11-19 — diagnósticos de herramienta serializables.** Un byte inválido
en el texto de reintento impedía guardar el historial y hacía caer al escritor
de continuaciones y al llamante enlazado. Con ReqLLM y HTTP local, el TAR previo
se detenía tras un POST. Con la corrección, el modelo recibió `choose ? B`,
envió el argumento corregido y terminó en tres POST con un efecto. En ETS el
registro llegó a `completed`. Una lista de palabras clave conserva su
diagnóstico de fallo o reintento sin exponer el modelo de un `RunError` anidado.

**2026-11-19 — audiencia de resultados MCP.** Por stdio, `get-annotated-message`
de `@modelcontextprotocol/server-everything` 2.3.1 devolvió texto e imagen con
`audience: ["user"]`. El siguiente turno de `ExAgent.run/3` recibió el texto
y un aviso de imagen. Con `get-structured-content`, el modelo recibió una sola
copia del objeto que el servidor también incluía como bloque de texto.

**2026-11-19 — descubrimiento por nombre de argumento.** En el catálogo stdio
de Playwright MCP 0.0.86 (25 herramientas), 26 de 75 consultas pasaron de
vacías a tener coincidencias. Entre ellas, `width height` encontró
`browser_resize` y `reduced motion` encontró `browser_emulate_media`.
Las 48 consultas con resultados previos conservaron la lista y su orden,
al igual que las 29 de Filesystem MCP 2.4.0 (16 herramientas) que ya
tenían resultados. En un historial JSON de la versión anterior, una búsqueda
vacía y recortada descubrió `browser_resize` al restaurar, mientras que el
resultado completo conservó su lista vacía. Pasaron 55 pruebas offline de
Search, MCP y OutputLimit.

Al cargar el nuevo módulo en una VM con servidores creados desde el TAR anterior,
el historial con resultado completo siguió funcionando. Con un resultado
recortado, el índice antiguo produjo `FunctionClauseError` antes de llamar al
modelo. Un servidor nuevo con `Search.new/1` recuperó la herramienta del mismo
historial JSON y respondió en una petición. Se documenta la migración y se
difiere la compatibilidad del índice en caliente hasta que la necesite un consumidor.

**2026-11-19 — búsqueda antes de compactar.** Con 32 herramientas, un umbral de
1200 tokens y `keep_recent: 0`, poner Search primero evitó la petición al
resumidor y conservó el primer mensaje de un historial corto. En orden inverso
hubo un resumen. Con un historial largo ambos órdenes resumieron una vez. Tras
restaurar por JSON dos resultados recortados, entregados en mensajes separados
y en orden inverso, los cuatro runs ofrecieron las mismas herramientas en una
sola petición al modelo principal.

**2026-11-19 — verificación integrada del lote.** Pasaron las nueve fases de
`bin/check` en Elixir 1.20.0/OTP 29.1.1. La suite offline pasó 2610 pruebas
en ese entorno y en Elixir 1.18.4/OTP 28.0, con 32 excluidas en ambos
(semilla 37556). El TAR del control, anterior a esta anotación, tiene SHA-256
`8a8bda7b60ad3ed5f5ceb9bb2136e51247a4665b45b81d5461bc17c9d48b6ee1`.
Sus cuatro perfiles de instalación pasaron ocho pruebas cada uno en 1.18.4 y
1.20.4. El control estricto de los perfiles devolvió 1 por avisos de TOML en
ambas versiones y de WebSockex y gproc en 1.20.4. Sobre el mismo TAR pasaron
las diez pruebas PostgreSQL y las catorce fases de recuperación en PostgreSQL
17.4. Dos VM que reanudaron la misma referencia produjeron un solo efecto.
Al perderse la respuesta de un COMMIT se recuperó el recibo en la misma
revisión. La restauración conservó cinco registros idénticos byte a byte.
Las pruebas de proveedores reales quedaron fuera de esta verificación.

**2026-11-19 — intentos de herramienta en Eval.** Ante JSON truncado o un array, `tool_called("lookup", times: 0)` daba un aprobado falso. Ahora cuenta la llamada registrada por nombre y aplica la decodificación solo si hay filtro `:args`. Frente a un historial sin llamada, `Report.compare/2` detectó ambas regresiones con cero ejecuciones de la herramienta. Pasaron las 45 pruebas de Eval y las 21 de documentación offline.

**2026-11-19 — reintentos con Fallback anidado.** Con ReqLLM y HTTP local, tanto en buffered como en SSE, dos candidatos con HTTP 503 y un tercero sano recibieron 9+9+1 POST con dos reintentos en ambos niveles y 3+3+1 al desactivar los reintentos exteriores. Los cuatro runs terminaron con `request_limit: 1` y `request_count: 1`. La guía recoge la cota por candidato.

**2026-11-19 — compatibilidad del lote en Elixir 1.18.4 / OTP 28.0.**
Una copia aislada del checkout compiló con `--warnings-as-errors` y pasó
254 pruebas offline de Eval, Jobs, salidas estructuradas, retención,
sesiones y evidencia de herramientas (semilla 37556). También pasaron los
ejemplos de recuperación de documentos y coordinación por turnos.
En un intercambio bidireccional con Elixir 1.20.0 / OTP 29.1.1, ambas VM
leyeron y reescribieron el mismo historial JSON byte a byte. El juez recibió
transcripciones idénticas con dos respuestas de herramienta en orden inverso:
la segunda llamada tenía el resultado omitido y la primera conservaba `null`.

**2026-11-19 — atribución de evidencia en llamadas paralelas.** Al intercambiar
los IDs de dos resultados de búsqueda en un historial importado, el juez recibía
el mismo texto para dos atribuciones distintas. Tras revisión en Orca, el
transcript numera las llamadas antes de recortar y conserva ese número en el
retorno correspondiente, incluso si los resultados llegan en mensajes separados.
La asociación se renueva en cada respuesta del modelo porque algunos adaptadores
reutilizan IDs. La comparación por `Eval.run/3` distinguió las dos atribuciones
sin mostrar los IDs originales. Pasaron 78 pruebas offline.

Un historial parcial también mostraba `returned: null` al juez cuando la
herramienta había devuelto 32.000 bytes y el límite era de 8.192. Ahora el
transcript indica que falta el resultado, tanto al alcanzar el límite de la
herramienta como el del checkpoint. El nulo real conserva `null` y un resultado
con solo el uso omitido conserva su contenido. Pasaron 91 pruebas offline,
incluida la comparación de cuatro historiales importados por `Eval.run/3`.

**2026-11-19 — contexto entre participantes.** El ejemplo de turnos enviaba
cuatro prompts idénticos. Ahora el host lee la última acción confirmada y la
pasa al siguiente agente. `Server.history/1` mostró la apertura y las tres
acciones previas en sus turnos correspondientes. La sesión cerró con cuatro
acciones registradas.

**2026-11-19 — petición de corrección desde un trabajo.** Una herramienta
que devolvía `{:retry, reason}` pedía corregir la entrada en el bucle
síncrono, pero `Jobs.background/2` anunciaba éxito con la tupla como texto.
Tras revisión en Orca, Jobs clasifica ese retorno como fallo y conserva el
diagnóstico. Con un intento por ruta, `wait_job`, `Jobs.status/2` y la
notificación coincidieron. En `Jobs.start/3`, una tupla envuelta en
`{:ok, valor}` sigue siendo un resultado. Pasaron 87 pruebas offline.

En una prueba TCP local, el servidor registró la operación y cerró la conexión
antes del acuse. La herramienta devolvió `{:unknown, reason}`. Tras revisión
en Orca, el trabajo termina como `:failed` y el diagnóstico pide verificar
el efecto antes de repetirlo. El servidor registró una operación por ruta
(síncrona y en segundo plano). Pasaron las 33 pruebas de Jobs.

**2026-11-19 — diagnósticos de Eval en la consola.** Un evaluador devolvió
stderr con el byte `0xFF`. El informe conservó los tres resultados, pero
`IO.puts/2` falló al escribirlo en un dispositivo Unicode. Tras revisión en
Orca, `Report.format/1` reemplaza el texto inválido al final del formateo.
El motivo original conserva el byte y el fallo siguiente sigue visible.
La salida pasó por `IO.puts/2` y `Jason.encode/1`. Pasaron 46 pruebas offline.

**2026-11-19 — referencias vacías con resultados estructurados.** Con la
misma referencia en blanco, `Eval.contains/1` omitía la puntuación de una
respuesta textual y asignaba cero a un recibo Ecto. Tras la revisión en Orca,
el evaluador comprueba si quedan términos antes de exigir texto. Ambos
informes registran ahora el criterio omitido y `Report.compare/2` devuelve
`regressed: []`. Pasaron 45 pruebas offline de Eval y las 108 combinaciones
de salida, referencia y recorte de espacios de la probeta por API pública.

**2026-11-19 — cambios de sesión tras un timeout.** Una llamada a
`take_turn/3` que perdió la respuesta dejó el contador en 1 al completarse
el cambio. Reenviarlo sin comprobar la versión lo llevó a 2. Con
`SharedState.propose_change/2`, una herramienta terminó en `:unknown`
mientras su cambio seguía en cola. La sesión aplicó una sola edición, el
reenvío con la versión original devolvió `:stale_state` y la edición se
restauró desde ETS. La guía explica cómo reutilizar la versión en el reintento.

**2026-11-19 — campos virtuales obligatorios en salidas Ecto.** El esquema
exigía `source` pero omitía su tipo y sus opciones. Un modelo de prueba que
seguía las propiedades agotó dos peticiones. Tras revisión en Orca, la
reflexión incluye los virtuales declarados obligatorios y conserva los
opcionales para el host. En ReqLLM con HTTP local, los modos herramienta y
nativo enviaron el enum entero `[10]` y devolvieron `:quote` en un POST cada
uno. Pasaron 61 pruebas offline. La comprobación de la huella anterior
devolvió `:continuation_output_changed` en ambos modos.

**2026-11-19 — campos obligatorios en la salida estructurada.** Dos llamadas
a `validate_required/2` sobre el mismo campo producían nombres repetidos en
`required`. Ecto aceptaba el recibo, pero los modos herramienta y nativo
fallaban al preparar el esquema. Tras revisión en Orca, la reflexión conserva
la primera aparición de cada nombre. Con ReqLLM contra un servidor local,
cada modo envió un POST con `["supplier", "amount"]` y devolvió el recibo
tipado. Pasaron 59 pruebas offline de reflexión, salida estructurada y ReqLLM.

**2026-11-19 — primera migración PostgreSQL.** En PostgreSQL 17.4, cuatro rondas de ocho llamadas simultáneas sobre objetos nuevos dieron 4 éxitos y 28 `unique_violation` por backend. Las llamadas posteriores pasaron. Con el bloqueo de migraciones de Ecto, una de seis llamadas creó ambos esquemas y cinco devolvieron `:already_up`. Las guías indican cómo serializar la creación. El bloqueo propio queda diferido hasta que un consumidor necesite migrar sin Ecto ni una tarea única de release.

**2026-11-19 — selección de tabla PostgreSQL.** Una opción mal escrita o
`table: nil` enviaba escrituras a las tablas predeterminadas de memoria y
snapshots. Tras revisión en Orca, ambos backends exigen un único nombre
válido cuando se configura la tabla. Un Repo de prueba registró cero
consultas ante las seis configuraciones inválidas y confirmó los destinos
al pasar el Repo solo, con opciones vacías y con tabla explícita. Pasaron
49 pruebas offline en Elixir 1.18.4/OTP 28 y 1.20.0/OTP 29.

**2026-11-19 — lectura de memoria por líneas.** En un archivo sembrado por
el host con 200.001 líneas, pedir las dos primeras o solo la última agotaba
un heap de prueba de 1.500.000 palabras. Tras la revisión en Orca, la
herramienta enumera y numera las líneas de forma perezosa. Ambas consultas
pasaron con un heap de 500.000 palabras, y 5.456 combinaciones de texto y
rango devolvieron la misma salida que antes, incluidos los errores. El
backend aún carga el ámbito completo y la vista recorre el archivo para
contar sus líneas. Pasaron 32 pruebas de memoria en cada entorno, Elixir
1.18.4/OTP 28 y 1.20.0/OTP 29. La comprobación independiente de
`str_replace` confirmó 2.217 ediciones únicas y 11.979 rechazos que
conservaron tanto el contenido como la versión.

**2026-11-19 — finalización de las fases Mix en `bin/check`.** En OTP 29,
una VM de pruebas interrumpida con SIGTERM devolvió 0 pese a tener una
aserción fallida en el log. Tras revisión en Orca, las cuatro fases Mix
registran su finalización al volver de la tarea. En una ejecución pública
de `bin/check`, interrumpir la suite en curso produjo `suite 70` y detuvo
el control antes de ExDoc y del TAR. Una aserción fallida en un archivo
de prueba temporal devolvió el código 2 original.
La suite offline completa en Elixir 1.18.4/OTP 28 contó 2628 pruebas,
32 excluidas y cero fallos con la semilla 37556.
En Elixir 1.20.0/OTP 29 pasaron las mismas 2596 pruebas, las nueve fases
de `bin/check` y la comprobación de los cuatro archivos `.done`. El TAR
verificado antes de registrar este resultado tiene SHA-256
`81ea9da54ffe2c4c9912ef0ce0aeecc94ef91ffcea5063e08db0db3bb4987919`.

**2026-11-19 — respaldo al abrir un stream.** ReqLLM stock conservaba la
causa de un cierre de conexión y de una espera agotada, pero en ambos casos
Fallback dejaba sin usar el respaldo con `retry_transport: true`. Tras la
revisión en Orca se reutilizó `RequestError.transport`. En dos servidores
HTTP locales, cada fallo previo al primer evento produjo un POST al primario
y otro al respaldo con la opción activa, y solo uno al primario por defecto.
Un timeout posterior al texto parcial terminó el stream con un único POST.
Un mensaje de error del proveedor que contenía «timeout» también terminó con
un único POST. Pasaron 107 pruebas offline en cada combinación verificada,
Elixir 1.18.4/OTP 28 y 1.20.0/OTP 29.

**2026-11-19 — inactividad de ReqLLM bajo un plazo de ejecución.** El transporte
recibía 30.000 ms aunque el candidato tuviera 113 ms configurados. Tras revisión
en Orca, cada candidato resuelve su timeout y el plazo solo puede acortarlo.
El transporte recibió 113 ms por herencia y 227 ms con configuración explícita.
Con dos servidores HTTP locales, un primario con 80 ms de inactividad y 350 ms
de espera dio paso al respaldo con `retry_transport: true`: un POST a cada uno
y respuesta final del respaldo. En streaming con 300 ms de espera, 80 ms
produjeron error y 900 ms permitieron terminar. Un valor `false` seleccionado
produjo cero POST. Pasaron 264 pruebas offline de modelos, plazos, aprobaciones
y reanudación en Elixir 1.18.4/OTP 28 y 1.20.0/OTP 29.

**2026-11-19 — presupuesto de tokens explícito en ReqLLM.** Con
`max_tokens: false`, el servidor HTTP local recibió un POST de streaming con
`max_tokens: 4096` y otro buffered con `max_completion_tokens: 4096` al usar
`reasoning_mode: :none`. Tras la revisión en Orca, ambos perfiles reservan
ese valor por defecto para `nil`. Al repetir el experimento se obtuvieron los
dos errores de configuración esperados y cero POST. Pasaron 58 pruebas de
opciones, streaming y razonamiento en Elixir 1.18.4/OTP 28 y 1.20.0/OTP 29.
La documentación de `ModelSettings` identifica qué adaptadores pueden usar
`:extra` y remite a los perfiles de ReqLLM.

**2026-11-19 — estructura del historial JSON al restaurar.** El lector
aceptaba `[null]`, que provocaba un `BadMapError` en el siguiente run, y
convertía `"parts": {}` en una lista vacía. Tras revisión en Orca, el lector
público y los snapshots comprueban los roles y exigen una lista de partes.
Los datos de la aplicación con claves que imitan al protocolo se conservan.
En HTTP local, tres importaciones inválidas produjeron cero POST y una
importación válida permitió continuar con un POST. Pasaron 315 pruebas
de historial, snapshots, continuaciones, retención y ReqLLM en Elixir
1.18.4/OTP 28 y 1.20.0/OTP 29.

**2026-11-19 — resultado nulo al persistir el historial.** Tras revisión en
Orca, una herramienta que devuelve `nil` conserva JSON `null`. Con ReqLLM y
HTTP local, tres peticiones incluyeron una única ejecución de la herramienta;
el turno original y el restaurado enviaron el mismo contenido de herramienta.
En VM separadas, el escritor nuevo y el lector nuevo conservaron el nulo al
reanudar; una fila antigua con `"nil"` conservó la cadena. Un trabajador
antiguo que guardó una pausa intermedia volvió a escribir el nulo como texto.
Pasaron 109 pruebas de historial, retención y continuaciones en Elixir
1.18.4/OTP 28 y 1.20.0/OTP 29.
La regresión de snapshot v4 también compara el historial completo tras
restaurar tres resultados: uno omitido con marcador, uno nulo y el texto
histórico `"nil"`. En 1.18.4 pasaron las 49 pruebas de retención,
reproducción del historial y reanudación que cubren este cambio.

**2026-11-19 — admisión de plazos en continuaciones.** Con `deadline: "10"`
o con un `deadline_at` inválido y un plazo monotónico válido, un run durable
llegaba a hacer una petición y guardar un registro completado. Tras revisión
en Orca, ambos errores se detectan también al reanudar. La prueba conservó
el registro aprobado íntegro y la posterior reanudación válida ejecutó la
herramienta una sola vez. Con ReqLLM por HTTP local, las cuatro combinaciones
de entrada inválida y modo directo/stream produjeron cero POST y cero
registros. El control válido hizo un POST y completó su registro. Pasaron
125 pruebas en Elixir 1.18.4/OTP 28 y 1.20.0/OTP 29.

**2026-11-19 — reintentos con la opción `:message`.** Una herramienta que
rechazaba un código obsoleto con `raise ExAgent.ModelRetry, message: texto`
terminaba el run en una petición. Tras revisión en Orca, el modelo recibió
la corrección, envió el código vigente y la consulta se completó una vez
en tres peticiones. También se contrastó la documentación de
`RequestError` con un 429 por HTTP local desde `Model.request/4`, `run/3`
y `run!/3`. Pasaron 78 pruebas en Elixir 1.18.4/OTP 28 y 1.20.4/OTP 29;
ExDoc generó las páginas verificadas de ambas excepciones sin avisos.

**2026-11-19 — cierre del stream al caer su guardián.** La caída durante
la enumeración añadía 1.001 ms en tres reproducciones porque el cierre
volvía a esperar un aviso de terminación ya consumido. En una segunda
secuencia, el guardián recibía la orden de cierre y moría antes de
procesarla. Un trabajador con `trap_exit` quedaba esperando demanda tras
terminar el consumidor. Ambos cambios se revisaron en Orca. Pasaron 73
pruebas en Elixir 1.18.4 y 1.20.0, incluidas las de cierre de transporte
HTTP local. La regresión del trabajador huérfano pasó 16 veces seguidas.

**2026-11-19 — campos obligatorios en parámetros de objeto.** Una herramienta
que declaraba cantidad positiva y SKU aceptaba un pedido sin SKU y con
cantidad cero. Tras revisión en Orca, los mapas literales con campos átomo
distintos generan propiedades obligatorias y admiten metadatos adicionales.
Con `Models.Test`, la llamada inválida devolvió `:validation_error` y la
corregida ejecutó la herramienta una vez. Con ReqLLM y HTTP local, el
esquema llegó en el POST; una respuesta con argumentos inválidos produjo
cero ejecuciones y el control válido produjo una en dos peticiones.
Pasaron 57 pruebas de esquemas, macros y adaptador en Elixir 1.18.4/OTP 28
y 1.20.4/OTP 29.

**2026-11-19 — recibos tras una pregunta larga.** Con una tarea de 2.023 bytes
y un presupuesto de 1.024, el juez perdió el recibo que justificaba la
respuesta. Tras la revisión en Orca, el renderizador compartido admite el
recibo corto junto a los extremos de la tarea. En un flujo de prueba por
`Eval.run/3`, el agente consultó la herramienta una vez y el juez encontró
la referencia solicitada en una transcripción de 893 bytes. Pasaron las 78
pruebas de Eval, validadores, asesor y límites de salida en Elixir 1.18.4
y 1.20.0.

**2026-11-19 — cobertura de un criterio obligatorio en Eval.** Al quitar
«Paris» de las expectativas, la misma respuesta «Berlin» pasó de suspender a
aprobar porque el segundo criterio solo exigía texto. `all_skipped_runs`
seguía en cero. Tras la revisión en Orca, cada criterio con puntuaciones
expone su denominador en `:scored`. La prueba por API distingue cuatro
intentos puntuados, dos de cuatro, abstención total y criterio ausente.
Pasaron las 41 pruebas de Eval en Elixir 1.18.4/OTP 28 y 1.20.4/OTP 29,
y las 21 pruebas de documentación en el entorno de desarrollo.

**2026-11-19 — aceptación del paquete y cierre de los nodos de prueba de ETS.**
Con el TAR de SHA-256 `42426986a6923af6d5fb3a9f652963dc68eb3e1181bce41c42a5742a5d02bd9b`,
la suite offline pasó en Elixir 1.18.4/OTP 28 y 1.20.4/OTP 29 (2577 pruebas
aprobadas y 32 excluidas en cada entorno). La primera ejecución en 1.18.4
reveló una carrera al detener los nodos de prueba de ETS. Tras la revisión
en Orca, ExUnit supervisa su ciclo de vida. Los dos casos pasaron 51 veces por
entorno y el cambio en la prueba dejó el TAR idéntico.
En cada entorno pasaron los ocho contratos de ejecución de cada perfil de
`package_acceptance` (`none`, `api`, `sdk`, `exporter`). El control estricto
de compilación terminó con código 1 por avisos de TOML en ambos entornos y
de WebSockex y gproc en 1.20.4. Con HTTP local, una herramienta seleccionada
con `max_retries: "0"` produjo cero POST y cero ejecuciones. Con el entero
`0`, se observaron dos POST y una ejecución de la herramienta.

En ese mismo TAR se verificaron por separado las 10 pruebas `:postgres`
en ambas versiones de Elixir, con PostgreSQL 17.4 y un socket privado.
Las 22 exclusiones restantes corresponden a proveedores reales. En 1.20.4/OTP 29
pasaron además las 14 fases de `postgres_acceptance`. Dos VM reanudaron la misma
referencia aprobada y SQL registró un ganador y un solo efecto. Al perder la
respuesta de un COMMIT, el reenvío recuperó el recibo en la misma revisión.
Tras caer la VM justo después de un efecto, la recuperación lo marcó como
incierto sin repetirlo. La restauración recuperó cinco registros idénticos
byte a byte y dos efectos. El runner confirmó el cierre del clúster y de sus
procesos. SHA-256 del informe: `75026525ea662929870b96d03869af576d7fc1a4ce00fa0d0d527b1eaa17c272`.

**2026-11-19 — veredictos de salida con formato Markdown.** Un revisor
devolvía FAIL en código en línea en dos consultas y el agente aceptaba una
respuesta incompleta al agotar la corrección de formato. Tras revisión en
Orca, el validador recoge el rechazo en la primera consulta. Con un reintento
de salida, el agente añadió el total solicitado y el revisor aceptó la
corrección. En Eval, las dos respuestas puntuaron 0 y 1 con una consulta
por caso. Pasaron 92 pruebas offline de validadores, evaluación y permisos.

**2026-11-19 — evidencia completa cuando la transcripción cabe.**
De 1009 bytes de transcripción, el juez habría recibido 893 con el límite
en 1024 y se perdía el dato central del recibo. Tras la revisión en Orca,
la prueba conserva los 1009 bytes. En un flujo con `Eval.judge/1`, un
revisor de prueba leyó el dato y aprobó al recibir exactamente 1024 bytes.
Con un byte más de entrada recibió 915 y el aviso de omisión. Pasaron 78
pruebas offline de evaluación, asesoría, validadores y recorte de salida.

**2026-11-19 — alta de un job con el almacén suspendido.** Con
`tool_timeout: 250` ms, el run hizo una petición y devolvió un resultado de
herramienta `:unknown` sin ID. Al reanudar el almacén se observó un efecto
y una notificación con el ID. `job_status` y una espera de `1.0` segundos
recuperaron el resultado. Con un plazo de 15 segundos venció primero la
llamada al almacén y la herramienta devolvió el mismo ID que la notificación
posterior. Tras la revisión en Orca se documentaron ambos resultados.
Pasaron las 31 pruebas offline de Jobs.

**2026-11-19 — referencias vacías en Eval.contains.** «Berlin» aprobaba
frente a `[" ", "Paris"]` con un umbral de 0,5. Tras la revisión en Orca,
la referencia vacía deja de aportar puntuación. Con dos intentos por caso,
el criterio de CI que exige aprobados y cobertura rechazó la respuesta
incorrecta y las referencias completamente vacías. Aceptó «Paris» en los
dos intentos. Pasaron las 44 pruebas offline de Eval y de evaluación del
framework. Se comprobó la búsqueda de espacios literales con `trim: false`.

**2026-11-19 — controles de herramientas seleccionadas por petición.**
Una capability pudo seleccionar `max_retries: "0"` y la herramienta se
ejecutó dos veces. Tras revisión en Orca, el runtime comparte la validación
con el constructor. Los tres controles inválidos se rechazaron en el primer
paso con cero peticiones y cero efectos. En una segunda comprobación, la
capability introdujo el error tras una ejecución correcta. Tanto en
`run/3` como en `run_stream/3` se conservó ese resultado y se evitó la
segunda petición. Con el entero `0`, ambos recorridos finalizaron con dos
peticiones y una sola ejecución de la herramienta. Pasaron 233 pruebas offline
de selección, controles, contadores, ReqLLM y reanudación.

**2026-11-19 — pasos, delegación e intentos HTTP.** Con ReqLLM y HTTP local,
un padre con dos pasos y un hijo con uno terminó con tres peticiones admitidas
y cuatro POST (padre, primario del hijo con 503, respaldo con 200 y padre).
Con `request_limit: 2` se impidió el último paso del padre. Con
`max_steps: 1` en el padre, el hijo completó su petición y el padre agotó
sus pasos. En ambos errores se observaron dos admisiones y tres POST.
La guía recoge el alcance de cada límite tras revisión en Orca.

**2026-11-19 — límites de pasos y reintentos leídos del entorno.**
Con `max_steps: "1"`, un flujo hizo tres peticiones y dos llamadas a una
herramienta. Con el entero `1` terminó tras una petición y una llamada.
Los dos presupuestos de reintentos también aceptaban el texto `"0"` y
permitían tres peticiones. Tras la revisión en Orca, los constructores
rechazan estas configuraciones. En Elixir 1.18.4/OTP 28 y 1.20.4/OTP 29
el mismo paquete pasó 26 pruebas por entorno. En los tres casos se comprobó
que al rechazar el texto los contadores de peticiones y efectos quedaron a cero.
En el checkout pasaron 338 pruebas de controles, salida, reintentos y
reanudación de composiciones persistidas.

**2026-11-19 — validación del plazo global de herramientas.** Un agente con
`tool_timeout: nil` llegaba a pedir trabajo al modelo y fallaba al ejecutar
la herramienta. Con cero se observó una ejecución del callback. Tras la
revisión en Orca, `new/1` exige un entero positivo. Pasaron 100 pruebas
focalizadas. En consumidores del mismo TAR, Elixir 1.18.4/OTP 28 y
1.20.4/OTP 29 pasaron las 10 pruebas de controles de ejecución. En ambos,
cuatro configuraciones inválidas produjeron cero peticiones y cero efectos.
Con `4_294_967_296` ms se completó el turno en dos peticiones y un efecto.

**2026-11-19 — cursores omitibles en herramientas.** La guía distingue un
argumento obligatorio que admite `null` de una propiedad opcional en
`Tool.new/1`. En cuatro ejecuciones con ReqLLM y HTTP local se comprobó el
esquema enviado. Omitir el cursor obligatorio detuvo la llamada antes del
callback. Con `null`, con texto y con el cursor opcional ausente, el callback
recibió respectivamente `nil`, el texto y el valor por defecto, una vez cada uno.
La suite offline del checkout pasó 2572 pruebas con 32 excluidas por las
etiquetas de integración y PostgreSQL. En el paquete local, las 86 pruebas
seleccionadas de Schema, OutputSchema, Eval y PubSub pasaron tanto en
Elixir 1.18.4/OTP 28 como en Elixir 1.20.4/OTP 29.

**2026-11-19 — listas de importes decimales en cambios Ecto.** Una inclusión
producía un campo de tipo número con opciones de tipo cadena. Una exclusión
dejaba pasar el importe reservado. Tras revisión en Orca, las reglas con
opciones incompatibles con JSON se conservan en el changeset. Se verificó
la compatibilidad con listas y objetos JSON ya admitidos. En dos peticiones
HTTP locales de salida nativa con ReqLLM, el modelo recibió los dos mensajes
de corrección de Ecto y la respuesta final se convirtió a Decimal. Pasaron
54 pruebas de esquemas y salida estructurada.

**2026-11-19 — opciones de arrays en salida estructurada.** Se reprodujo
la discrepancia entre el esquema y dos reglas `validate_subset/3` de Ecto:
el modelo podía elegir una etiqueta desconocida o un miembro excluido de un
enum entero. Tras revisión en Orca se reflejaron las listas de escalares
compatibles en `items.enum`. La prueba comprobó la intersección de dos listas,
valores mapeados y validación local de Decimal y rangos. Un modelo de prueba
eligió de las opciones ofrecidas y devolvió la selección tipada en un turno.
Pasaron 53 pruebas de esquemas y salida estructurada.

**2026-11-19 — reenvío de un formulario en Session.** Una acción del escritor
reenviada durante el turno del editor recibió `:not_your_turn`. Cuando volvió
a tocarle al escritor, el mismo reenvío pudo duplicar la edición. La receta
revisada en Orca compara la versión mostrada dentro de `take_turn/3`. Tras
restaurar la sesión desde ETS, el ejemplo rechazó el formulario antiguo con
`:stale_state`, conservó el snapshot, la revisión y el actor, y aceptó una
edición con la versión vigente. Pasaron 32 pruebas de Session y persistencia.

**2026-11-19 — cambio de conversación en un suscriptor.** Alternar dos topics
dos veces en el mismo proceso acumulaba dos altas en cada uno. Tras revisión
en Orca se incorporó la baja opcional por la API de PubSub. En Local y en
[Phoenix PubSub 2.3.0](https://hexdocs.pm/phoenix_pubsub/2.3.0/Phoenix.PubSub.html#unsubscribe/2)
retiró ambas altas del topic anterior. Los mensajes ya recibidos, el otro
topic y la suscripción de un segundo proceso se conservaron. Pasaron 45
pruebas de PubSub, Server, Session y namespaces.

**2026-11-19 — continuidad durante una caída de PubSub.** Con
`phoenix_pubsub` 2.3.0, un rechazo de difusión llegaba como `:ok` y un bus
parado provocaba una excepción. Tras revisión en Orca se corrigió la
propagación del error y el aislamiento de la difusión. Un Server completó
una herramienta una sola vez, conservó el historial y volvió a emitir en el
mismo proceso tras reiniciar el bus. Otra conversación con el mismo ID en
otro namespace quedó aislada. Una Session conservó su turno y estado durante
la caída y entregó el siguiente evento tras la suscripción. Pasaron las 43
pruebas de PubSub, Server, Session y namespaces.

**2026-11-19 — coste parcial en Eval.** Una petición contabilizó 12 céntimos
con precios de prueba y la siguiente carecía de información para tasarla.
El runtime conservaba el subtotal y Eval lo perdía. Tras revisión en Orca,
el informe muestra `known_cost_cents` y conserva `cost_cents: nil` cuando
falta el total. Un run terminado y otro fallido sumaron 24 céntimos conocidos,
con y sin evaluadores. También se verificó el formateo de un informe anterior.
Pasaron las 61 pruebas de Eval y del ámbito de ejecución.

**2026-11-19 — aceptación de Jobs, Fallback y Eval desde el paquete.** El TAR
`0e8d896dd190a2508993e19050b61db396c415308d2e3056a6aac16a72487fad`
pasó 98 pruebas en cada consumidor aislado (Elixir 1.18.4/OTP 28 y
1.20.4/OTP 29) con el mismo lock y ReqLLM 1.30.0. El padre arrancó un
`Jobs.agent_tool`; el hijo recibió un 503 sin cabecera de espera y obtuvo
la respuesta del respaldo dentro de su plazo. Cada ejecución produjo dos POST
locales y una notificación con el mismo ID y resultado que `job_status`.
Aceptación offline sin proveedor externo ni SDK OTel. La compilación de las
dependencias emitió avisos en TOML, y también en WebSockex en Elixir 1.20.4.
La suite offline del checkout, iniciada tras la corrección de memoria
compartida y antes de los últimos cambios en Jobs y Fallback, terminó con
2 562 pruebas aprobadas, 32 excluidas y código de salida 0.

**2026-11-19 — admisión de tiempos en Jobs.** OTP 29 rechazó en
`Process.send_after/3` una duración aceptada por la configuración anterior.
El almacén armaba ese temporizador después de arrancar la tarea. Tras revisión
en Orca, las entradas públicas comprueban la cota antes del envío. La regresión
cubre el timeout heredado, su sustitución explícita y la reserva de cinco
segundos de `wait/3`. Otro trabajo siguió activo y entregó su resultado.
Pasaron las 45 pruebas de Jobs y Server en OTP 29. En OTP 28 también se
comprobó que un temporizador y una llamada admiten 4 294 967 295 ms.

**2026-11-19 — evaluar herramientas en un lote.** Con dos llamadas a
`lookup_order` y un argumento inválido, `tool_called(times: 2)` pasó y el
callback se ejecutó una vez. El evaluador de la guía exigió dos retornos
`:succeeded` y falló. Con ambos argumentos válidos pasó y hubo dos
ejecuciones. En ExAgent los retornos quedan en `new_messages` y bastan para
este criterio. [Pydantic Evals](https://pydantic.dev/docs/ai/evals/evaluators/built-in/)
permite evaluar operaciones mediante consultas sobre spans. Tras revisión
en Orca se incorporó la receta al control de documentación. Pasaron sus
21 pruebas y las 38 de Eval.

**2026-11-19 — streaming con respaldo y logs del proveedor.** En HTTP local,
tomar un delta, una excepción del consumidor y la muerte del lector cerraron
el socket del respaldo tras dos POST por caso. Con ReqLLM 1.30.0, dos
marcadores sintéticos del cuerpo y las cabeceras de un 503 aparecieron en
Logger, incluso tras un respaldo exitoso. Estuvieron ausentes del error
público al probar el fallo directo y del historial al completar el run.
Se documentó el alcance del redactor en la guía de observabilidad.

**2026-11-19 — respaldo cuando el reintento local agotaría el plazo.**
Un 503 sin `Retry-After` terminaba el run antes de probar el respaldo. Un
mínimo explícito de cero sobre el mismo error sí llegaba al segundo modelo.
Tras revisión en Orca se aplicó el mismo criterio de admisión a ambas formas.
Las dos regresiones fallaron antes del cambio y luego pasaron las 21 pruebas
de Fallback. Con ReqLLM stock sobre HTTP local, tanto en buffered como en
streaming, se observaron dos POST (uno por modelo), una petición lógica y
la salida del respaldo dentro del plazo de cuatro segundos.

**2026-11-19 — delimitadores en avisos de trabajos.** El escape de
`Jobs.notification/1` reconocía etiquetas con mayúsculas y solo modificaba
las escritas en minúsculas. Tras la corrección, la regresión de éxito y error
cuenta un único par exterior. Un trabajo fallido avisó a un Server y el modelo
de prueba recibió el diagnóstico escapado. `Jobs.status/2` conservó el
diagnóstico original. Pasaron las 44 pruebas de Jobs y Server.

**2026-11-19 — edición de una nota por dos sesiones.** Dos escritores leyeron
el mismo archivo con `Memory.tool/2` y cambiaron líneas distintas. Con
`create` ambos recibieron éxito y solo quedó la segunda edición. Con
`str_replace` quedaron ambas y un intento posterior sobre el texto antiguo
se rechazó. Se reprodujo en ETS y PostgreSQL 17.4. En PostgreSQL el rechazo
conservó además la versión del registro. Pasaron las 30 pruebas de memoria.
Tras revisión en Orca se precisó la garantía por comando en la
guía y se ajustó la descripción que recibe el modelo. Se verificaron las
descripciones por defecto, de solo lectura y personalizada, y la guía en
HexDocs. La [referencia de Anthropic](https://platform.claude.com/docs/en/agents-and-tools/tool-use/memory-tool#create)
admite la sobrescritura que ExAgent ya ofrecía.

**2026-11-19 — integridad de los archivos en Memory.update/3.** La prueba de
regresión reprodujo en ETS la sustitución de un archivo por un `MapSet` vacío.
Con la corrección, un conjunto vacío, uno con un par ruta-texto y un `Date`
devuelven `:invalid_memory_files` y conservan el archivo y su versión. Pasaron
las 30 pruebas de memoria offline y se comprobaron los tres casos en PostgreSQL
17.4 aislado. La lectura de un registro ETS antiguo con un struct devolvió
`:invalid_memory_record`.

**2026-11-19 — resultados de peticiones asíncronas del Server.** Tras un
efecto y un fallo del modelo, el suscriptor recibió la petición correlacionada
con un resultado parcial que contaba una herramienta. Con aprobación pendiente
recibió `:run_paused`, una referencia de continuación y cero efectos. La
receta anterior seguía esperando `:run_finished`. Tras revisión en Orca se
verificó el `receive` de la guía para éxito, fallo, pausa y cancelación.
Pasaron 20 pruebas de documentación y 45 de eventos, Server y continuaciones.

**2026-11-19 — porcentajes extremos en el informe de evaluación.** Con
399 aciertos de 400, el encabezado y el criterio `equals` mostraban 100 %.
Con un solo acierto mostraban 0 %. Tras revisión en Orca, el informe imprime
`>99%` y `<1%` en esos casos. Se verificaron también tasas exactas de 0 %,
25 % y 100 %. Pasaron 42 pruebas focalizadas de Eval y escenarios del framework.

**2026-11-19 — preguntas al asesor desde adaptadores Elixir.** Una llamada
con `%{question: "..."}` pasaba la validación y después abortaba el run padre
antes de consultar al asesor. Tras revisión en Orca, la herramienta usa la
misma normalización de claves que Jobs y Search. El asesor recibió el texto
original una vez. Un mapa con ambas claves se rechazó antes de consultar.
Pasaron 61 pruebas focalizadas y 34 con el paquete instalado en Elixir 1.18.4.
Por separado se comprobaron el tamaño, UTF-8 y el recuento de bytes omitidos
en 1.305 recortes de salidas multibyte.

**2026-11-19 — consulta de un trabajo después de su notificación.** En un
Server con modelo de prueba, el aviso quedó encolado antes de `wait_job`.
El turno original leyó el resultado con tres peticiones al modelo. El aviso
inició un segundo turno con una petición más, el mismo `job_id` y el mismo
resultado. Un contador confirmó una sola ejecución de la herramienta. Tras
revisión en Orca, la guía precisa cuándo una espera suprime el aviso.

**2026-11-19 — literales negativos en uniones de parámetros.** Una herramienta
que declaraba `-1 | 0 | 1` ejecutó su cuerpo con el valor 7. Tras revisión
en Orca, el esquema conserva los tres valores. Con el paquete instalado se
verificó el rechazo de 7 y una sola ejecución con -1 en el siguiente intento.
También se comprobó la unión de un literal negativo con texto. Pasaron 65
pruebas focalizadas en Elixir 1.20.0 y 56 en un consumidor Elixir 1.18.4/OTP 28.

**2026-11-19 — rangos enteros en argumentos de herramientas.** Un parámetro
`value :: 1..5` generaba un esquema abierto y una puntuación de 6 llegaba al
cuerpo. Tras revisión en Orca, el esquema incluye ambos extremos. En un run
local el primer intento con 6 devolvió un error de validación y el segundo,
con 3, ejecutó el cuerpo una sola vez. Se comprobaron también límites negativos
dentro de una lista con elementos anulables. Pasaron 65 pruebas focalizadas
y 56 en un consumidor temporal con el paquete instalado en Elixir 1.18.4/OTP 28.

**2026-11-19 — diagnóstico de aprobaciones pendientes.** Un marcador ficticio
de factura aparecía al inspeccionar la respuesta de `pending_approvals/2`.
Tras revisión en Orca se oculta el campo `args` en la inspección de la
solicitud. El revisor autorizado pudo leer el valor completo y aprobar esa
misma operación. Se verificó que el nombre de herramienta y el identificador
de operación siguen visibles. Pasaron 62 pruebas de continuaciones.

**2026-11-19 — retención y reentrega de trabajos.** Con un registro terminal,
dos entregas de la misma referencia sumaron dos peticiones y un efecto. Tras
podarlo con `prune_page/4`, otra entrega creó un `record_id` nuevo y elevó los
totales a cuatro peticiones y dos efectos. Tras revisión en Orca, la guía y
la receta explican cómo coordinar la retirada de referencias con la retención.

**2026-11-19 — descripciones de herramientas en scripts y releases.** Buscar
`kilometres` en un catálogo definido en memoria perdía la única coincidencia
porque la descripción vivía en el bloque Docs del BEAM. Tras revisión en
Orca, recompilar la herramienta incorpora el `@doc` que precede a la macro.
Se verificó la búsqueda en memoria, la descripción con `docs: false` y una
llamada desde un BEAM procesado por `Mix.Release.strip_beam/1` cuyo bloque
Docs ya no existía. Un módulo anterior conservó su descripción al cargarlo
sin recompilar. En disco, construir 250 herramientas documentadas pasó de
21,2 ms a 0,017 ms (medianas de nueve muestras locales con cuatro schedulers).
Pasaron 81 pruebas focalizadas y 20 de documentación.

Dos consumidores temporales instalaron el mismo TAR (SHA-256
`5a667154ac65bc68fdebfaa43e31d0b4cee04f3bfb5b734e82f965d619c198fa`)
y ejecutaron `MIX_ENV=prod mix release --path dist` en Elixir 1.18.4/OTP 28
y 1.20.0/OTP 29. Desde cada release trasladada a otro directorio,
`bin/package_acceptance eval 'ReleaseCatalog.Check.run()'` confirmó la ausencia
del bloque Docs. El modelo de prueba descubrió la herramienta por su
descripción, corrigió 7 a -1 y ejecutó el cuerpo una sola vez en cuatro
peticiones. La compilación emitió avisos de dependencias.

**2026-11-19 — argumentos opcionales en herramientas.** Una declaración con
valor por defecto y cuerpo constante compilaba y anunciaba el operador de
Elixir como nombre del parámetro. Tras revisión en Orca, las dos macros
diagnostican en compilación los valores por defecto y los patrones en la firma.
Se verificó por `ExAgent.run/3` la alternativa con `Tool.new/1`: omitir
la precisión dio 2 y pasar 0 dio 0. El callback aplicó el valor por defecto.
Pasaron 61 pruebas focalizadas en Elixir 1.20.0 y 52 con el paquete instalado
en Elixir 1.18.4/OTP 28. El soporte de defaults directamente en la macro se
reconsiderará cuando una aplicación lo necesite.
[Anotación default en JSON Schema](https://json-schema.org/understanding-json-schema/reference/annotations)

**2026-11-19 — guardas de herramientas declaradas con macros.** Se reprodujo
por llamada directa y desde `ExAgent.run/3` un porcentaje de 120 al pasar
`6` a una función restringida a `1..5`. Tras revisión en Orca, ambas macros
conservan la guarda en la cláusula compilada. Las pruebas comprueban que
`3` devuelve 60, que `6` deja el cuerpo sin ejecutar y que una guarda puede
leer un límite de `ctx.deps`. Se verificó también una guarda local definida
con `defguardp` y una alternativa con un segundo `when`. Pasaron 42 pruebas
focalizadas y 24 pruebas de herramientas y esquemas con el paquete instalado
en Elixir 1.18.4/OTP 28.

**2026-11-19 — aislamiento de métricas opcionales en Eval.** En una suite de
dos casos, un target función con `usage: :unknown` impedía obtener el informe
incluso para el caso válido. Tras revisión en Orca, cada métrica inválida
queda ausente y los evaluadores reciben la respuesta original. Con entrada
negativa y 12 tokens de salida, el informe mostró entrada desconocida y los
12 de salida. Se verificaron también los ceros conocidos en runs fallidos.
Pasaron 41 pruebas focalizadas en Elixir 1.20.0 y las 37 de Eval con el
paquete instalado en un consumidor temporal Elixir 1.18.4/OTP 28.

**2026-11-19 — descubrimiento y trabajos en un consumidor del paquete.** Se
compiló el TAR local (SHA-256
`eb9f3596b3f8b2bbfc12f09799f7e9e1eccd7d4c893745b9380ef952160d8720`)
en una aplicación temporal con Elixir 1.18.4 y OTP 28. Pasaron 219 pruebas de
diez suites. En un escenario adicional con el modelo de prueba, Search ofreció
`DescribeDBInstances` después de que OutputLimit recortara el resultado de la
búsqueda a 256 bytes. El agente lanzó dos trabajos y los consultó en orden
inverso por su `job_id`. Recibió el error legible de uno y el resultado del
otro. Eval contó cuatro peticiones y cinco llamadas a herramientas. Dos
contadores independientes confirmaron una ejecución de cada trabajo. Tras
revisión en Orca, se conserva la cobertura focal existente.

**2026-11-19 — consumo incremental de una ejecución.** En un run local,
la herramienta ya había ejecutado su acción al recibir el primer delta.
Detener la enumeración cerró el worker. Volver a enumerar el mismo stream
ejecutó la acción por segunda vez. Tras la revisión en Orca, la primera
receta de streaming imprime los deltas en directo y obtiene el resultado
terminal en esa misma pasada. Se comprobó también un rechazo del validador
tras emitir texto provisional. Pasaron 20 pruebas de documentación y 16
pruebas focalizadas de streaming y regresión.

**2026-11-19 — retención de trabajos terminados.** Con el historial lleno,
1.000 trabajos locales por `Jobs.start/4` y `Jobs.wait/3` tardaron 16,9 ms
con 256 resultados, 19,2 ms con 4.096 y 35,0 ms con 20.000 (medianas de
cinco lotes). Se verificó la expulsión por orden de finalización con
trabajos activos y cancelados. Tras revisión en Orca se conserva la cola
actual. Reabrir si una aplicación retiene decenas de miles de resultados
y un perfil de carga muestra que la expulsión domina el tiempo del store.

**2026-11-19 — resultados de Jobs con claves equivalentes en JSON.** Un
callback devolvía dos etiquetas con claves Elixir distintas y un lector
JSON perdía una. Tras revisión en Orca, Jobs conserva el éxito y recurre
al texto de `inspect` acotado. El trabajo se ejecutó una vez y se comprobó
el mismo resultado en `Jobs.wait`, en `wait_job` y en la notificación.
Con un máximo de 120 segundos, `wait_job` aceptó `100.0` y rechazó
`100.5` por esquema. Pasaron 64 pruebas focalizadas y 37 de Jobs y recorte
con el paquete instalado en Elixir 1.18.4.

**2026-11-19 — resúmenes de compactación por idioma y versión.** Dos
agentes sobre el mismo historial restaurado compartían un memo. El
segundo recibió el resumen del primero y su resumidor se invocó cero
veces. La guía ahora muestra dos hijos de supervisor con identificadores
distintos. Al ejecutar esa configuración, cada agente recibió el idioma
pedido y cada resumidor se invocó una sola vez. Pasaron las 37 pruebas
focalizadas de compactación. La revisión en Orca difiere una opción para
particionar un único proceso hasta que un host la necesite para muchas
políticas dinámicas.

Al fusionar un lote grande con el resumen anterior, se recorría la lista
desde el principio para recuperar cada mensaje nuevo. Tras revisión en Orca,
la fusión crea un índice temporal una vez. Con 12.000 mensajes previos y
12.000 añadidos (3,61 MB de JSON), la mediana de cinco llamadas locales
a `Summary.compact/2` con cuatro schedulers y un resumidor constante pasó
de 261,5 a 44,9 ms. Con 200 previos y dos añadidos se midieron 0,38 y
0,36 ms. Coincidieron las entradas del resumidor y las proyecciones
en tres ventanas de retención con intercambios de herramientas, descontando
solo la hora de creación del mensaje de resumen. Pasaron las 37 pruebas
focalizadas de compactación.

**2026-11-19 — búsqueda por siglas en catálogos de operaciones.** Con
descripciones vacías, buscar `DB instances` no encontraba la operación
`DescribeDBInstances`. Tras revisión en Orca, un agente la recibió en el
siguiente turno. La regresión comprueba que gana frente a `ListInstances`
y conserva las búsquedas por nombre exacto, `OAuth` e `IPv6`. Una consulta
parcial como `dbinstances` puede requerir separar las palabras. Pasaron
43 pruebas focalizadas y 16 de búsqueda y recorte con el paquete instalado
en Elixir 1.18.4. [Operación de referencia de Amazon RDS](https://docs.aws.amazon.com/AmazonRDS/latest/APIReference/API_DescribeDBInstances.html)

**2026-11-19 — claves equivalentes en peticiones MCP.** Una llamada
directa podía enviar dos valores bajo el mismo nombre JSON al mezclar
una clave átomo y una cadena dentro de una lista de objetos. Tras revisión
en Orca, ambos transportes detectan la colisión al codificar. Las pruebas
contaron cero envíos y cero peticiones pendientes para el mapa ambiguo.
La siguiente llamada válida llegó una sola vez con ambos campos intactos.
Pasaron 116 pruebas focalizadas y 87 pruebas de protocolo y transportes
con el paquete instalado en Elixir 1.18.4.

**2026-11-19 — resultado estructurado inválido en MCP.** Un servidor que
devolvía una lista en `structuredContent` como única salida producía un
éxito vacío en stdio y HTTP. Tras la revisión en Orca, ambos clientes
informan `:invalid_tool_result` y pueden atender la llamada siguiente.
Se comprobó también la precedencia de los bloques de texto, la proyección
del objeto válido y el éxito vacío cuando el campo está ausente. La prueba
HTTP local contó una petición por llamada. Pasaron 114 pruebas focalizadas
y 85 de protocolo y transportes con el paquete instalado en Elixir 1.18.4.

**2026-11-19 — opciones de salida al componer changesets.** La guía que
recibía el modelo incluía `draft` aunque solo `ready` cumplía ambas listas
de inclusión. Elegir el primer valor agotaba los reintentos. Tras revisión
en Orca, el modelo de prueba eligió `ready` y terminó en una petición.
La regresión compara el esquema y Ecto en diez casos, con listas solapadas,
exclusiones acumuladas y listas disjuntas en un campo opcional. Pasaron
79 pruebas focalizadas y las 21 pruebas de reflexión con el paquete
instalado en Elixir 1.18.4.

**2026-11-19 — matrices y listas de objetos.** Una matriz de enteros
admitía por esquema filas planas o con texto, aunque el changeset las
rechazaba. Una lista de mapas también admitía números. Tras revisión en
Orca, el esquema describe los elementos en cada nivel. Un agente de prueba
recibió el esquema y devolvió una matriz y una lista de objetos en una
petición. Se difiere el esquema de valores para mapas con claves dinámicas
hasta verificar un caso de uso con proveedores estrictos. Las dos pruebas
nuevas fallaron antes del arreglo. Pasaron 78 pruebas focalizadas en
Elixir 1.20 y las 20 de reflexión con el paquete instalado en 1.18.4.

**2026-11-19 — fechas y horas en salidas estructuradas.** La revisión
en Orca validó sustituir los nombres de formato obtenidos con `inspect`
por los formatos JSON estándar de fecha e instante UTC. Una agenda pasó
de JSON a valores Ecto en una petición, con conversión del desplazamiento
a UTC y conservación de microsegundos y fechas en listas. JSV con formatos
activos aceptó la agenda y rechazó cuatro entradas inválidas. La instalación
local de Python jsonschema carecía de la comprobación opcional de
`date-time`. Pasaron 76 pruebas focalizadas en Elixir 1.20 y las 18 de
reflexión del esquema con el paquete instalado en Elixir 1.18.4.

**2026-11-19 — longitud de texto en salidas estructuradas.** Un grafema
con acento combinante y una etiqueta de dos bytes pasaron el changeset y
el run local, pero el esquema derivado excluyó ambos valores. La guía
muestra cómo usar `count: :codepoints` cuando el campo debe coincidir con
un validador JSON externo. Ecto y Python jsonschema coincidieron en tres
casos alrededor del límite de 80 puntos de código. La revisión en Orca
recomendó conservar las cotas publicadas y reconsiderarlas si un consumidor
necesita grafemas o bytes con restricciones impuestas por su proveedor.
Pasaron 52 pruebas focalizadas y la validación del sitio ExDoc.

**2026-11-19 — referencias breves en resultados recortados.** En una
prueba con `ExAgent.run/3` y `max_bytes: 256`, una pista corta dejó visibles
el encabezado y el total de un recibo. Una referencia de más de 300 bytes
perdió su final y desplazó ambos datos. La receta de `on_truncate` ahora
usa un ID corto generado por el almacén. Tras la revisión en Orca se
conserva el recorte de pistas de texto que ya admite la API. Pasaron
las siete pruebas de `OutputLimit` y la validación de enlaces de ExDoc.

**2026-11-19 — verificación conjunta de los cambios acumulados.** El
control local `bin/check` terminó con 2541 pruebas offline aprobadas
y 32 excluidas, documentación y enlaces válidos, y el paquete construido
y comprobado en aislamiento. La suite general comenzó antes del ajuste
multimodal y las 65 pruebas de la entrada siguiente lo comprobaron después.
Por separado pasaron los 10 casos etiquetados `:postgres` y las 14 fases
de recuperación con PostgreSQL 17.4 en clústeres temporales. Al perderse
el acuse de un commit, la repetición recuperó el recibo con la misma
revisión. Dos máquinas virtuales compitieron por reanudar el flujo y solo
una ejecutó la herramienta. Los proveedores de pago quedaron fuera.

**2026-11-19 — tarea multimodal en el juez de evaluaciones.** Un caso
con texto y PDF recibía una puntuación distinta al expresar sus tipos
como átomos. El juez recibía dos marcadores de imagen y perdía la pregunta.
La revisión en Orca validó reconocer ambas formas al proyectar la tarea.
La regresión por `Eval.run/3` fallaba en uno de dos casos equivalentes.
Ahora los dos generan el mismo mensaje y aprueban, sin incluir datos
adjuntos ni URL de imagen. Pasaron 65 pruebas focalizadas en Elixir 1.20.0
y las mismas 65 con el paquete instalado en 1.18.4.

**2026-11-19 — presupuestos con modelos de respaldo.** La guía y la
documentación de `Fallback` explican cómo estimar el coste cuando los
candidatos tienen precios distintos. En una prueba offline, el primario
devolvió 503 y el respaldo respondió con 12 tokens de entrada y 3 de
salida. El estimador recibió el grupo y calculó 0,063 céntimos con las
tarifas del ejemplo. Con un umbral de tokens y sin límite de peticiones,
`:strict` aceptó el uso informado y `:estimated` rechazó la ejecución antes
de la primera petición. Un lote de dos herramientas con saldo para una
produjo dos retornos `:not_executed` y cero efectos. Tras revisión en
Orca, se aplaza ampliar el callback hasta que un consumidor necesite
tarifar por candidato durante el run. Pasaron 40 pruebas focalizadas,
20 pruebas de documentación y la comprobación del sitio generado.

**2026-11-19 — argumentos de Jobs y memoria en modelos Elixir.** La
notificación de un trabajo fallido coincidió con el estado almacenado,
pero cuatro herramientas de Jobs fallaban con claves átomo que el esquema
aceptaba. Memoria respondía que faltaba el comando. Tras la revisión en
Orca, Jobs, memoria y búsqueda usan el normalizador JSON existente en sus
callbacks. El agente de prueba inició un solo trabajo hijo, obtuvo su
resultado y canceló y consultó otro. Dos claves equivalentes se rechazaron
antes del alta o la cancelación. Pasaron 126 pruebas offline y 67 pruebas
de Jobs, memoria y búsqueda con el paquete instalado en Elixir 1.18.4.

**2026-11-19 — nombres internacionales en Agent Skills.** ExAgent rechazaba
los ejemplos chino y ruso del validador de referencia, pero admitía un
nombre con salto de línea final que el modelo no conseguía cargar. Tras la
revisión en Orca, las pruebas cubren esos casos, el límite de 64 puntos de
código y los duplicados tras normalizar. Un modelo local cargó `技能`, usó
su herramienta y la recuperó tras serializar el historial. Un consumidor
importó `café` en forma descompuesta y releyó correctamente el archivo
editado con el nombre compuesto. Pasaron 60 pruebas focalizadas en Elixir
1.20.0 y las mismas 60 con el paquete instalado en Elixir 1.18.4.

**2026-11-19 — instrucciones UTF-8 al importar habilidades.** La carga con
clave átomo conservó instrucciones y herramientas tras restaurar el historial
JSON. Un archivo con cuerpo Latin-1 entraba en el catálogo pero fallaba al
cargarlo. Tras la revisión en Orca, el importador devuelve `:missing_content`
al descubrirlo. Corregir el archivo permite importarlo y sus ediciones
posteriores se leen bajo demanda. Pasaron 58 pruebas en el repositorio y las
mismas 58 contra el paquete instalado en Elixir 1.18.4. En la muestra externa
volvieron a cargar 44 habilidades de OpenAI y 18 de Anthropic. La restante
sigue excediendo el límite de descripción.

**2026-11-19 — consultas de herramientas diferidas desde modelos Elixir.**
La recuperación tras un fallo de la herramienta conservó su nombre al
restaurar el historial JSON. En cambio, una búsqueda con `%{query: "lookup"}`
pasaba el esquema y fallaba con `FunctionClauseError`. Tras la revisión en Orca,
la búsqueda y la lectura de la consulta desde el historial admiten ambas
representaciones de la clave. La regresión ejecutó la herramienta descubierta
y volvió a ofrecerla al restaurar el historial con el resultado recortado.
Pasaron 84 pruebas offline y 57 contra el paquete instalado en Elixir 1.18.4.

**2026-11-19 — herramientas de texto existentes de LangChain para Elixir.**
Tras la revisión en Orca se añadió una receta en la guía de herramientas.
Dos consumidores aislados ejecutaron el ejemplo extraído de la guía con el
paquete local, LangChain 0.15.8 y Elixir 1.18.4 y 1.20.0. Un argumento
inválido se rechazó antes de ejecutar el cuerpo. Con cuatro unidades y un
precio de siete en `ctx.deps`, el parser calculó 28, el cuerpo se ejecutó
una vez y el dato privado de `processed_content` quedó fuera del historial.
En 1.20.0 se comprobó además el esquema explícito, la concurrencia y los
resultados de error. Revisar la receta al cambiar de minor de LangChain.
[Contrato de LangChain.Function 0.15.8](https://hexdocs.pm/langchain/0.15.8/LangChain.Function.html).

**2026-11-19 — integridad del catálogo MCP paginado.** Un servidor stdio
local ofreció `lookup` en la primera página y omitió `tools` en la segunda.
El cliente devolvió la primera página como catálogo completo. Tras la
revisión en Orca, la misma llamada devuelve `:invalid_tools`. Una página
vacía con cursor sigue permitiendo recuperar las herramientas posteriores.
Pasaron 123 pruebas offline de MCP e integraciones y 53 contra el paquete
instalado en Elixir 1.18.4. Se verificó también el perfil stdio con el SDK
oficial de Python 2.2.0, incluido el cierre del proceso.
[Esquema de ListToolsResult](https://github.com/modelcontextprotocol/modelcontextprotocol/blob/main/schema/2025-06-18/schema.ts#L757-L764).

**2026-11-19 — respuestas de herramientas MCP por stdio.** Un servidor local
que omitía `content` devolvía un falso éxito con los metadatos del sobre en
el texto de la herramienta. Tras la revisión en Orca, el cliente devuelve
`:invalid_tool_result` si falta la lista de contenido o si `isError` tiene
un tipo incorrecto. En el mismo proceso, la siguiente respuesta válida con
`content: []` y datos estructurados entregó solo el JSON esperado. Pasaron
122 pruebas offline de MCP y sus integraciones y 52 pruebas de protocolo y
cliente contra el paquete instalado en Elixir 1.18.4.

**2026-11-18 — historiales de Eval pendientes de entrega.** En 24 casos con
concurrencia dos y el primer intento bloqueado, el llamante conservaba los
22 historiales intermedios de 1.000.231 bytes. Tras la revisión en Orca,
las tareas sin evaluadores envían solo los campos necesarios del resultado.
La misma prueba encuentra cero de esos binarios tras la recogida de basura
y conserva orden, puntuaciones, estado, uso y coste de los 24 intentos.
Pasaron las 63 pruebas de Eval y memoria en el repositorio y contra el
paquete instalado en Elixir 1.18.4. La suite offline iniciada con el cambio
de índices de memoria, antes del ajuste de Eval, terminó con 2.533 pruebas
superadas y 32 excluidas.

**2026-11-18 — índices de línea en la herramienta de memoria.** Un archivo
de una sola línea de 31.000 bytes se leyó entero con `[1, 1]`. La lectura
con `[1.0, -1.0]` y la inserción tras la línea `1.0` pasaban el esquema
pero fallaban en el comando. Tras la revisión en Orca, ambos comandos
aceptan enteros en cualquiera de esas representaciones. La regresión
comprueba la posición editada, la lectura hasta el final y el rechazo de
fracciones y cadenas. En archivos de 1 a 16 líneas se comprobaron 9.984
lecturas e inserciones equivalentes, incluidos índices fuera de rango.
En PostgreSQL 17.4 local, insertar tras `1.0` guardó una sola línea
y leer `[2.0, -1.0]` devolvió esa línea y la siguiente.
[Tipos numéricos de JSON Schema](https://json-schema.org/understanding-json-schema/reference/numeric).

**2026-11-18 — lectura de continuaciones.** En un registro sintético válido
de 472 KB, la mediana de siete lecturas fue de 58 ms con `Record.decode` y
36 ms reutilizando el lector de MCP y validando el registro. Se aplaza
compartir el lector hasta observar diferencias en la detección de duplicados
o medir que la decodificación domina una reanudación completa.

**2026-11-18 — historial importado de habilidades cargadas en paralelo.**
Separar los dos resultados de `load_skill` en mensajes consecutivos dejaba
fuera la segunda habilidad. Tras la revisión en Orca, la prueba por API
pública conservó las dos herramientas y el cuerpo original de ambas
habilidades al compactar un historial JSON, incluso con un archivo editado
en disco. Pasaron 93 pruebas offline focalizadas y 56 contra el paquete
instalado en Elixir 1.18.4.

**2026-11-18 — importación de catálogos Agent Skills.** En 62 de 63
archivos, nombre y descripción coincidieron con PyYAML y `load_skill`
devolvió el cuerpo completo. Fueron 44 de OpenAI y 18 de Anthropic.
`claude-api` tenía 1068 caracteres de descripción, frente al máximo
especificado de 1024. Tras la revisión en Orca se documentó la selección
por directorio. En un consumidor Elixir 1.18.4, el ejemplo anunció las 62
habilidades al modelo de prueba y registró la rechazada. La comprobación
abarcó metadatos y texto de instrucciones. [OpenAI, revisión 49f948f](https://github.com/openai/skills/tree/49f948faa9258a0c61caceaf225e179651397431/skills)
y [Anthropic, revisión e4bb5d9](https://github.com/anthropics/skills/tree/e4bb5d960d87126ff3b3a8af1a104b7db67560ba/skills).

**2026-11-18 — evaluación de funciones que devuelven solo la respuesta.**
El juez fallaba antes de consultar al revisor y copiaba los metadatos del
target en el motivo del fallo. Tras la revisión en Orca, un resultado con
solo `:output` generó una petición de revisión con tarea, respuesta y un
aviso de historial ausente. Un historial mal formado generó cero peticiones.
La comprobación de cero llamadas exige una lista de mensajes del intento.
Pasaron 60 pruebas focalizadas y las 33 pruebas de Eval contra el paquete
instalado en Elixir 1.18.4.

**2026-11-18 — avisos de repetición con herramientas de estado.** En una
secuencia de lectura, actualización y lectura se obtuvieron 0 y 1 con los
mismos argumentos. El aviso detectó la repetición pero aseguró que el
resultado sería idéntico. Tras la revisión en Orca, el mensaje pide comprobar
el resultado más reciente. Pasaron 28 pruebas focalizadas y 21 contra el TAR
en Elixir 1.18.4. El escenario parte de un
[caso de llamadas alternas en OpenCode](https://github.com/anomalyco/opencode/issues/47759).

**2026-11-18 — búsqueda exacta en varias líneas.** Al pedir `read_file` y
`write_file` en líneas separadas con un máximo de dos resultados, el catálogo
ofrecía `read_write_file` y dejaba fuera `write_file`. Tras la revisión en
Orca se corrigió el separador. Pasaron 27 pruebas focalizadas y 20 contra
el paquete en Elixir 1.18.4. Al cargar dos historiales generados con el
paquete anterior, el resultado completo conservó sus nombres y el recortado
recuperó las dos herramientas solicitadas.

**2026-11-18 — recuperación de resultados recortados.** Dos llamadas en
turnos distintos podían compartir `call_0`. Con la receta anterior, el
segundo resultado sobrescribía el primero. Tras la revisión en Orca, la
guía usa una referencia del almacén por resultado y la anuncia al confirmar
la escritura. Ejecuté el bloque de la guía con tres llamadas con el mismo ID:
`read_output` recuperó los fragmentos omitidos de A y B, y el fallo al
guardar C dejó solo el aviso de omisión. El patrón de recuperar fragmentos
bajo demanda también aparece en [Deep Agents](https://docs.langchain.com/oss/python/deepagents/context-engineering).

**2026-11-18 — notificación tras vencer una espera local.** Un almacén Jobs
suspendido perdía el aviso de fin si el cliente capturaba el timeout y seguía
vivo. Ahora comprueba el plazo local de la llamada. Con el timeout real y el
resultado en cola, llegó una notificación tanto al registrar tarde la espera
como al suspender el almacén después de registrarla. En dos nodos BEAM, la
revisión descartó una política que duplicaba la entrega remota en condiciones
normales. El caso remoto sano recibió únicamente su respuesta con la versión
final. Pasaron 29 pruebas de Jobs y 124 contra el TAR en Elixir 1.18.4.

**2026-11-18 — cierre del stream y límite de fragmentos.** Con
`ExAgent.run_stream/3`, ReqLLM stock y un servidor SSE local que mantenía la
respuesta abierta tras el primer delta, el servidor observó el cierre del
socket en tres casos independientes: `Enum.take/2`, excepción del consumidor
y muerte de su proceso. Un modelo propio rechazó el fragmento de texto 4097
y completó la petición con 4097 actualizaciones de uso o de argumentos. Tras
la revisión se difiere un contador adicional: el uso sustituye la muestra
anterior y las vistas previas se entregan al callback. Se ha aclarado el
alcance en la [guía de streaming](../../guides/runtime-and-events.md). Se
reconsiderará si un adaptador real muestra un coste excesivo por esos eventos.

**2026-11-18 — recuperación de una excepción de casteo.** Al recibir un
valor JSON que un tipo Ecto propio no podía convertir, el modelo perdía su
reintento porque el casteo de diagnóstico también lanzaba. Tras la revisión
previa en Orca, esa segunda excepción produce un error de validación genérico
que omite los datos de entrada. El modelo de prueba corrigió la salida en la
segunda petición. En modo nativo con cero reintentos se detuvo tras la
primera. Pasaron 71 pruebas offline focalizadas y 95 contra el paquete
instalado en Elixir 1.18.4.

**2026-11-18 — vocabulario de listas de Ecto.Enum.** Un campo de estados
con mapeo entero anunciaba elementos sin restricciones al modelo. El revisor
validó reutilizar el vocabulario del enum escalar. Tras el rechazo de `[9]`,
el modelo de prueba leyó las opciones del esquema, devolvió `[1]` y la
aplicación recibió `[:done]`. Pasaron 110 pruebas focalizadas y 93 contra
el TAR instalado en Elixir 1.18.4.
En una prueba conjunta con ReqLLM stock y transporte local, las dos
peticiones de Chat llevaban el tipo de los importes y el vocabulario del
estado anidado. La herramienta sumó 7 y 8 una sola vez y ExAgent devolvió
el estado tipado `:done`.

**2026-11-18 — salidas Ecto anidadas sin changeset.** Tras reproducir el
fallo al preparar el esquema, el revisor de Orca validó usar el casteo de
embeds de Ecto tanto para hijos con changeset como para hijos sin él. Una
excepción de un changeset con embeds vuelve como error de validación junto
con los errores de casteo escalares. En modo herramienta y nativo, el modelo
de prueba corrigió un hijo inválido en dos peticiones. Pasaron 42 pruebas
focalizadas y 91 contra el paquete instalado en Elixir 1.18.4, incluidas las
de la iteración de listas.

**2026-11-18 — listas en herramientas Elixir.** El revisor de Orca validó
equiparar `list(T)` y `[T]` tras comprobar que la primera forma permitía
pasar texto a una herramienta que esperaba enteros. La prueba del bucle
registra el error de argumentos y una única ejecución con `[1, 2]`, que
devuelve 3. Pasaron 49 pruebas contra el paquete instalado en Elixir 1.18.4.
Con una aprobación guardada en ETS para el esquema anterior, la nueva
definición produjo `:continuation_tools_changed` antes de ejecutar la
herramienta. Al rehidratar la definición original se ejecutó una sola vez.
La suite offline iniciada con esta corrección pasó 2518 pruebas, con 32
excluidas. Los cambios en salidas Ecto posteriores se verificaron en sus
pruebas focalizadas y contra el TAR final.

**2026-11-18 — reutilización de acciones de Jido.** Una acción de Jido Action
2.3.2 se ejecutó a través de una herramienta de ExAgent en un consumidor
aislado. Hex rechazó la combinación con Jido Action 2.4.0 por los requisitos
de Zoi. La receta pública queda diferida hasta contar con dos versiones
estables actuales compatibles. [Pruebas de Jido Action y de eventos con Jido Signal en dos VM](dependencies-history.md#compatibilidad-con-jido-action--2026-11-18).

**2026-11-18 — límites numéricos en salidas estructuradas.** Un changeset
que exigía mínimos de 0 y 80 mostraba 0 al modelo. El esquema ahora anuncia
80 en ambos órdenes. Un límite `Decimal.new("0.10")` bloqueaba la preparación
del esquema. Ahora Ecto rechaza 0,05 con el mensaje exacto
`must be greater than 0.10` y acepta 0,2. Pasaron 62 pruebas offline de
esquemas, salidas y continuaciones, y 36 con el TAR en Elixir 1.18.4.

**2026-11-18 — metadatos propios en validación de salidas.** Un changeset
con un validador etiquetado mediante un átomo funcionaba en Ecto, pero
impedía que ExAgent llegase a pedir la primera salida. Ahora el modelo recibe
las restricciones representables. En la regresión, el changeset rechazó el
primer valor y el modelo corrigió el campo en la segunda petición. Pasaron
60 pruebas offline de esquemas, salidas y continuaciones, y 34 pruebas
contra el TAR instalado en Elixir 1.18.4.

**2026-11-18 — corrección de salidas estructuradas con campos embebidos.**
Un recibo con el segundo nombre en blanco devolvía `{"errors":[]}` al
modelo. Tras incluir la ruta `["items", 1, "name"]` y el mensaje de Ecto,
un modelo de prueba corrigió ese artículo en un reintento en modo herramienta
y en modo nativo. Pasaron 58 pruebas offline de esquemas, salidas y
continuaciones, y 20 pruebas contra el TAR instalado en Elixir 1.18.4.

**2026-11-18 — ediciones de memoria con coincidencias solapadas.** Reemplazar
`---` por `X` en `----` escribía `X-` pese a que también podía significar
`-X`. La herramienta ahora pide más contexto y conserva contenido y versión.
Se probaron también caracteres UTF-8 y coincidencias en distintas líneas.
Pasaron 35 pruebas de memoria y límites de salida en Elixir 1.20.0 y las
mismas 35 contra el TAR en Elixir 1.18.4. En este último, 7.650 combinaciones
de texto y fragmento coincidieron con una búsqueda independiente que probó
cada posición inicial.

En una medición de `Memory.preload/3` con 100 archivos de 1.200 bytes,
el presupuesto de 8.000 bytes incluyó seis archivos completos y generó
8.202 bytes de prompt con el listado y la envoltura. La mediana de 51
llamadas locales fue de 436 µs. Se difiere la optimización del renderizado
de archivos omitidos hasta que haya una necesidad medida en una aplicación.

**2026-11-18 — intentos pausados en Eval.** Una prueba de tarea sin evaluar
la salida dio `pass_rate: 1.0` mientras su herramienta esperaba aprobación.
El informe ahora identifica esos intentos y ofrece `summary.paused_runs` para
CI. Un criterio que esperaba la pausa siguió aprobando sus dos repeticiones.
Pasaron 63 pruebas offline de evaluaciones y continuaciones. Sobre el TAR
instalado en Elixir 1.18.4 pasaron las 31 pruebas de Eval y la regresión con
una aprobación real del runtime.

**2026-11-18 — trabajo de agente detenido por aprobación.** Se reprodujo
un `job_status` de éxito sin salida mientras el run hijo seguía pendiente.
Ahora el job termina en `failed` con instrucciones para que el host revise
y reanude ese run. Se verificaron el estado que recibe el modelo, la
notificación y la espera. Hubo cero efectos antes de la aprobación y uno
tras reanudar explícitamente el mismo run. Pasaron 74 pruebas offline de
Jobs, aprobaciones y continuaciones. El caso nuevo también pasó con el
paquete instalado en Elixir 1.18.4.

**2026-11-18 — dos vistas de una misma aprobación.** La segunda sesión de
LiveView seguía mostrando el botón de aprobar después de que la primera
guardase la decisión. La prueba reprodujo el fallo con la receta anterior.
Con la corrección, la segunda vista mostró el estado aprobado y retiró el
botón sin intervención. El contador se mantuvo en una petición de modelo y
cero ejecuciones de herramienta. Pasaron ocho pruebas de integración con
LiveView 1.2.12, Oban 2.24.1 y PostgreSQL 17.4. La actualización automática
requiere una decisión a través del Server y una vista que siga esa petición.

**2026-11-18 — reanudación en streaming sin referencia.** Una llamada a
`resume_stream/3` con `nil` inició un run nuevo con dos peticiones al modelo
de prueba y una llamada a herramienta. Tras la corrección, la misma entrada
produjo un único error terminal con cero peticiones y efectos. Una referencia
ausente o antigua mantuvo intacto un registro aprobado que luego se reanudó
con su referencia vigente. Pasaron 74 pruebas de runtime y streaming, y
17 casos seleccionados de aprobación y reanudación. Con el TAR instalado en
Elixir 1.18.4 se comprobaron seis rechazos por las dos API, un almacén vacío
y un stream nuevo que terminó correctamente.

**2026-11-18 — verificación conjunta.** Pasaron los nueve pasos de
`./bin/check` en Elixir 1.20.0, incluidas 2.504 pruebas offline, con 32
exclusiones. Se ejecutaron por separado las diez pruebas etiquetadas
`:postgres` con PostgreSQL 17.4. Todo el código de `lib/` coincide con la
copia verificada. Las dos comprobaciones siguientes cubren los cambios
posteriores en las pruebas y las guías. Los proveedores de pago quedaron
fuera de esta ejecución.

**2026-11-18 — pruebas estrictas en dos versiones de Elixir.** En 1.20.4
pasaban los 72 casos seleccionados, pero el comando terminaba con código 1.
Cinco callbacks de prueba usaban el valor devuelto por `send/2` como
condición, pese a que el mensaje siempre era verdadero en esa expresión.
Tras separar el envío y el retorno, los 72 casos pasaron con
`--warnings-as-errors` en Elixir 1.18.4 y 1.20.4. En aplicaciones aisladas
con el mismo TAR pasaron los 174 casos de la selección ampliada en ambas
versiones. La compilación desde cero todavía emite avisos de dependencias.

**2026-11-18 — aprobación y entrega de Oban en una transacción.**
La [guía de colas](../../guides/recipes/framework-integrations.md#queue-delivery) explica cómo evitar
que una caída deje una aprobación guardada sin trabajo para reanudarla. Con el
mismo Repo de PostgreSQL, la prueba observó la aprobación y la fila de Oban
dentro de la transacción. Al revertirla, recuperó el registro pendiente íntegro
y la fila desapareció. La misma solicitud pudo confirmarse después. Cinco
entregas produjeron un solo efecto en ese escenario. Pasaron siete casos de
integración con Phoenix, LiveView y Oban sobre PostgreSQL 17.4.

**2026-11-18 — identidad de conversación en la receta LiveView.**
`Server.health/1` expone el identificador de agente. Una vista que recibió
el PID de otra conversación del mismo namespace rechazó tanto el refresco
como una conexión nueva, sin presentar su aprobación pendiente. Pasaron 47
pruebas de Server, continuaciones y namespaces. En el TAR con SHA256
`884a1fb2bdb92fce1e9623653861047efc2c4219536eae698ac161b7b2c70192`
pasaron siete casos con Phoenix 1.8.15, LiveView 1.2.12, Oban 2.24.1 y
PostgreSQL 17.4. Cinco entregas de Oban produjeron un efecto. Tras la caída
de una VM, la siguiente conservó el estado incierto y hubo cero repeticiones
del efecto. La aplicación debe resolver un PID estable durante cada operación.

**2026-11-18 — diagnóstico de admisión antes de ejecutar herramientas.**
Un máximo de 2.048 bytes por retorno podía atribuir el rechazo a un
historial con límite de 8 MiB. El error ahora da la reserva y el límite
correctos (`4.459 > 2.048` en la reproducción). Si el lote tampoco cabe en el
historial, se informa ese límite primero. Pasaron 76 pruebas de memoria,
límites de salida y retención, incluidos dos escenarios con cero efectos.
Pasaron además cuatro casos seleccionados de restauración con historial
limitado y 62 pruebas sobre el TAR instalado en Elixir 1.18.4.

**2026-11-18 — escrituras de memoria en vuelo tras reiniciar ETS.** Se
reprodujo una sobrescritura silenciosa en `Memory.update/3` al recrear un
scope mientras su callback estaba en curso. Pasaron 25 pruebas de memoria
con la corrección, incluidas la lectura de los ficheros nuevos en el
reintento y el rechazo de una versión antigua en la escritura condicional.
Las mismas 25 pruebas pasaron con el TAR instalado en Elixir 1.18.4. Pasaron
también las tres pruebas del backend de memoria sobre PostgreSQL 17.4 real.

En la misma revisión de memoria, el diagnóstico de una edición ambigua en
una lista de 500 tareas pasó de 2.522 a 175 bytes. Conservó el total exacto,
las diez primeras ubicaciones y la indicación de 490 coincidencias más. La
prueba por `ExAgent.run/3` verifica que la herramienta deja intactos el
contenido y la versión del registro. Pasaron 33 pruebas de memoria y límites
de salida.

**2026-11-18 — instalación y revisión del backend stock.** Se rastrearon
los avisos de compilación de los cinco perfiles hasta sus dependencias
transitivas. La revisión independiente recomendó conservar ReqLLM 1.30.0.
El TAR 1.31.0 sigue usando las dependencias que emiten los avisos del perfil
base y descarta las cabeceras en los errores HTTP buffered. Pasaron 229
pruebas offline sobre el lock actual. [Detalle de instalación](../../development/dependencies.md).

**2026-11-18 — coste de los informes de progreso sin observador.**
En un run directo con streaming de 502.000 bytes se construían 4.006 mapas
de resultado aunque solo se entregaba el terminal. Con la comprobación del
callback se construyó uno. Se entregaron los mismos 4.001 deltas y hubo
4.009 lecturas de estado del ámbito en ambas mediciones. Con observador se
entregaron los 4.006 informes. Queda diferida la optimización del ensamblado
de prefijos por delta, que también afecta a Server y RunStream. Pasaron
112 pruebas offline de streaming, retención y ámbito de ejecución, incluidas
cancelaciones con un servidor HTTP local.

La medición reveló que el modelo de pruebas intercalaba deltas vacíos al
separar palabras. Una respuesta de 2.048 palabras y 4.096 bytes agotaba la
cuota de fragmentos. Tras corregir la separación en `Models.Test`, se
entregaron 2.048 deltas con contenido en una petición. Pasaron también
4.096 fragmentos reales y se rechazó el fragmento 4.097. Pasaron 97
pruebas offline de streaming, contratos y retención. Otras 34 pruebas de
streaming y del contrato del runtime pasaron con el TAR instalado en Elixir 1.18.4.

**2026-11-18 — admisión de flujos durables al construirlos, sin publicar.**
Un flujo con 16 ramas válidas individualmente superaba el presupuesto de su
identidad. El constructor admite los 65.536 bytes de JSON finales y rechaza
65.537. Pasaron 76 pruebas de definición, ejecución, aprobación y recuperación
de flujos y composiciones. En Elixir 1.18.4, el TAR pasó las dos nuevas
regresiones y los ejemplos de coordinación y fan-out. Las identidades de un
router y de un flujo paralelo coincidieron byte a byte con el TAR anterior.

**2026-11-18 — errores de Jobs consultables por el agente, sin publicar.**
Un byte inválido en el diagnóstico de un trabajo hacía fallar el run que
consultaba su estado. El caso de regresión comprueba que el agente recibe
`failed` con el texto legible y termina su turno. Pasaron 34 pruebas de
Jobs y límites de salida, incluidas las de recorte y notificación, tanto en
el checkout con Elixir 1.20 como en una instalación del TAR con Elixir 1.18.4.

**2026-11-18 — abstenciones de evaluadores visibles en CI, sin publicar.**
Quitar la respuesta esperada de un caso subió la tasa de aprobados al 100 %
con una salida idéntica. El informe ahora cuenta cada intento exitoso en el
que todos los evaluadores se abstuvieron. Se comprueban los informes antiguos,
las repeticiones, los fallos del target y los intentos puntuados parcialmente.
En Elixir 1.20 pasaron 83 pruebas de evaluación, validadores y permisos.
En Elixir 1.18.4 pasaron las 57 de evaluación y validadores usando el TAR
local y el grafo de dependencias de la aplicación de prueba. La documentación
se generó con advertencias tratadas como errores y pasó el control de enlaces.

**2026-11-18 — revisión de permisos con argumentos completos, sin publicar.**
Con 8.192 bytes de JSON, el aprobador recibió todo el objeto y se ejecutó
una vez la herramienta. Con 8.193 bytes hubo cero consultas y cero
ejecuciones bajo la política predeterminada. Un callback de escalado recibió
la llamada íntegra y pudo aprobarla explícitamente. Pasaron las 80 pruebas
offline de validadores, permisos, permisos con MCP y evaluación.

**2026-11-18 — verificación integrada y del paquete local.** En la copia
congelada a las 19:40 UTC pasaron las nueve fases de `bin/check`, con 2.471
pruebas aprobadas y 32 excluidas de la suite offline. Esa copia también
pasó las integraciones con Phoenix LiveView y Oban sobre PostgreSQL 17.4.
El TAR posterior, con las correcciones de seis módulos, tiene SHA256
`6e0e55109151b96513d5e5c3230145dcde7e27730a37af09ae3b5d257ce6f511`.
Las 165 regresiones de las áreas modificadas pasaron en el checkout con
Elixir 1.20/OTP 29 y en una aplicación que instaló ese TAR con Elixir
1.18.4/OTP 28 y resolvió dependencias desde cero. También pasaron la
generación y los enlaces de la documentación, el aislamiento del paquete y
las 40 pruebas de ejecución repartidas entre cinco perfiles de consumidor.
Los cinco controles estrictos de instalación terminaron con código 1 por
advertencias al compilar dependencias (TOML, WebSockex o gproc según el
perfil). El paquete sigue sin publicar.

**2026-11-18 — plazo de admisión en Fallback, sin publicar.** Tras un 503,
el preflight del respaldo consumió el plazo restante. Antes, `ExAgent.run`
llamaba al modelo 16 ms tarde con timeout de recepción cero y descartaba
su respuesta. Ahora el respaldo recibe cero llamadas. El run devuelve el
503 en `model_request_failed` y cuenta una petición lógica. Pasaron 34 pruebas
de Fallback y timeouts, incluida la enumeración diferida del stream. El
control limita el inicio de intentos y no interrumpe callbacks ya iniciados.

**2026-11-18 — texto retenido por Jobs, sin publicar.** Un resultado de
200 bytes extraído de un binario de 1 MiB retenía ese MiB en el almacén,
también cuando se devolvía como error. Al finalizar el trabajo se copia el
texto sólo si su binario de respaldo es mayor. Asimismo, un `ModelRetry`
de 10.752 bytes llegaba íntegro al almacén. Los retornos directos y envueltos
ahora respetan el límite ordinario de error de 2.048 bytes. La verificación
mide el respaldo de las cadenas guardadas y comprueba sus extremos UTF-8.
En el TAR con esta corrección pasaron 82 pruebas de Jobs, Eval, validación
de salidas y límites de herramientas en Elixir 1.18.4/OTP 28.

**2026-11-18 — instalación inicial.** La portada, el README y la guía
inicial mezclaban referencias a tres versiones. Los tres ejemplos de
instalación usan ahora el requisito `~> 2.3.0`, coherente con la versión
publicada en Hex. El probe comprueba el requisito contra la versión de la
aplicación compilada sin instalar dependencias. Pasaron sus 20 pruebas.

**2026-11-18 — evidencia para jueces y asesores, sin publicar.** Con un
límite de 1.024 bytes, un recibo largo desaparecía por completo. La misma
transcripción pasó de 61 a 915 bytes y conservó tanto el identificador
como el total de la compra. Pasaron 58 pruebas de Eval, validación de
salidas y límites de herramienta, incluida la inspección del prompt del juez,
la integridad UTF-8 y una conversación breve conservada byte a byte.

**2026-11-18 — llamadas sin argumentos en Eval, sin publicar.** Una tool
recibió `%{}` y se ejecutó correctamente, pero `Eval.tool_called/2` contó
cero llamadas porque el modelo había omitido los argumentos. El evaluador
ahora entrega ese mismo mapa vacío al filtro. Una cadena JSON que representa
una lista sigue sin contar. Pasaron las 26 pruebas de Eval.

El TAR local acumulado con SHA256
`398b4534c9b37f71022fb58c4338b9e7b4429264c2767da8c54fac0194fd9a33`
pasó 103 pruebas en una aplicación consumidora con Elixir 1.18.4/OTP 28.
Se ejercitaron Eval, Jobs, compactación, RepeatGuard, búsqueda y límites de
salida. Al construirlo, sus 210 archivos coincidían byte a byte con el
checkout. Pasaron también los enlaces de la documentación y el control de
aislamiento del paquete.

**2026-11-18 — posición de avisos de RepeatGuard, sin publicar.** Dos
respuestas idénticas con umbral dos insertaban un aviso también después de
la primera llamada. Una tercera repetición podía reescribir el recuento
anterior. El guard conserva el aviso de cada aparición en la proyección y
alinea las ocurrencias retenidas desde el final cuando se resume el historial.
Las 42 pruebas de RepeatGuard y compactación comprobaron los recuentos dos y
tres, el prefijo de partes enviado al modelo, el límite de la tarea actual y
el tratamiento de proyecciones con copias adicionales.

**2026-11-18 — cancelación de esperas de Jobs, sin publicar.** El almacén
libera el registro y el temporizador al observar la salida del cliente.
Las 21 pruebas de Jobs cubrieron una finalización ya en el buzón, un timeout
tardío, dos clientes con uno aún vivo y la entrega de la notificación.
Se verificó además un `Jobs.wait/3` entre dos nodos BEAM en loopback.
Tras desconectarlos, el trabajo permaneció en ejecución, el temporizador
quedó cancelado y el callback recibió el resultado al terminar.
El TAR de esta iteración pasó las 28 pruebas de Jobs y Tool.Search en
un consumidor local con Elixir 1.18.4/OTP 28.

**2026-11-18 — búsquedas con IDs reutilizados, sin publicar.** Tras dos
búsquedas exitosas de herramientas distintas, el catálogo perdía la primera
cuando se recortaban los resultados y el modelo reutilizaba el ID de llamada.
La consulta se resuelve ahora en el turno que produjo el resultado. Pasaron
14 pruebas de búsqueda y límites de salida con IDs reutilizados, respuestas
paralelas, resultados mixtos, restauración desde JSON y orden de carga.
También se comprobaron cuatro POST de ReqLLM stock contra un servidor HTTP
local. El catálogo anunciado añadió primero `alpha`, luego `beta`, y el
primer POST del nuevo run tras restaurar el historial conservó ambas en orden.

**2026-11-18 — retención de historiales en Eval, sin publicar.** En una
evaluación sin criterios y con concurrencia uno, el llamante conservaba
12 historiales terminados (12.583.068 bytes de binarios sintéticos) mientras
esperaba al último caso. Ahora recoge los campos del informe a medida que
recibe los resultados. En la misma barrera, después de GC, se observaron
cero binarios del tamaño del marcador. La prueba mide referencias del
llamante, no la memoria total de la VM. Con evaluadores se mantiene la fase
de puntuación posterior para que cada criterio pueda consultar el resultado
completo. Pasaron las 24 pruebas de Eval, incluidos timeout, salida, excepción,
resultado parcial y orden de los intentos repetidos. Las 24 también pasaron
desde el TAR local instalado en un proyecto de prueba con Elixir 1.18.4/OTP 28.

**2026-11-18 — nombres de criterios en Eval, sin publicar.** Dos criterios
`matches` con resultados opuestos generaban una sola métrica del 50 %.
Eval ahora avisa una vez antes de ejecutar los casos. Usar nombres explícitos
produce dos métricas del 100 % y del 0 %. En 2.x se admite la agrupación
existente. El plan para la próxima versión mayor es exigir nombres únicos.
Pasaron las 22 pruebas de Eval, incluidos el orden del aviso, las repeticiones,
la puntuación por caso y el formateo de informes históricos.

**2026-11-18 — errores HTTP de streaming, sin publicar.** Ante un 429
con espera de 60 segundos, la ruta pública de streaming de ReqLLM 1.30
entregó el estado y la cabecera en una causa HTTP estructurada. ExAgent
ahora conserva el estado y normaliza la espera. Fallback puede elegir el
respaldo antes de emitir contenido. Se verificaron 71 pruebas offline de
fallback, streaming, timeouts y seguridad. Con servidores HTTP locales se
contaron un POST a cada candidato al pasar al respaldo, dos al mismo tras un
503 sin cabecera y uno cuando la conexión se cortó después de un fragmento.

En OpenAI chat buffered, el mismo backend stock conservó el estado y perdió
la cabecera. Con backoff cero se observaron dos intentos en 59 ms. Se
descartó el plugin experimental de Req 0.7.5 tras la revisión previa. La
[guía de modelos](../../guides/models-and-limits.md#retry-and-fall-back-to-another-model)
explica cómo evitar reintentos contra esa cuota.

La verificación integrada iniciada a las 18:53 UTC pasó los nueve controles
de `bin/check`. La suite offline ejecutó 2.449 pruebas y excluyó 31.
Pasaron la generación de documentación, enlaces, TAR y aislamiento. La
suite ya estaba en marcha durante los cambios posteriores a Eval, PostgreSQL
y Jobs, cuya evidencia focal y de consumidor se registra por separado.

**2026-11-18 — retención en Jobs, sin publicar.** La clausura de notificación
retenía un historial sintético de 1.441.792 bytes hasta terminar el trabajo,
aunque el callback recibía una lista vacía. Una tool de un argumento también
enviaba al almacén un historial que nunca podía usar. Tras validación previa
con Claude, se construyen ambas clausuras con los datos que usan. La prueba
observa la petición entre procesos, el estado retenido y el contexto entregado
al callback; las tools con contexto conservan la conversación. Estas cifras
miden presencia de contenido en términos BEAM, no ahorro de RAM residente.

El TAR local de esta iteración (SHA256
`b1c60975b8e8a7edcea4094bd6b52011e4e2c09dc72db5c341d86c11b8bb0e71`)
se instaló en dos consumidores sin SDK de tracing opcional, con el lock del
checkout. Pasaron 8 contratos en Elixir 1.18.4/OTP 28 y 8 en 1.20.0/OTP 29.
En ambos se ejecutaron las recetas empaquetadas de job y composición con
aprobación. Se comprobó además la retención de la notificación en 1.18 y el
informe Eval en 1.20. El control estricto de dependencias salió con código 1:
15 advertencias de TOML en 1.18 y 38 de TOML/WebSockex en 1.20. El paquete
se construyó para la prueba local, sin publicación.

**2026-11-18 — confirmación de alta en Jobs, sin publicar.** Tras la revisión
previa con Claude, las tools distinguen alta confirmada, rechazada e incierta.
El ID de un alta incierta permite consultar el trabajo original. La prueba de
timeout real usa un store suspendido y comprueba efecto y notificación; la
prueba de capacidad mantiene un trabajo activo y confirma que una petición
rechazada después del timeout no ejecutó el callback. La recuperación tras
pérdida de la VM sigue siendo responsabilidad de la aplicación.

**2026-11-18 — proyección PostgreSQL en páginas de continuaciones, sin publicar.**
Al listar un ámbito con ocho snapshots ajenos, los cuerpos ajenos recibidos
por el Repo pasaron de 1.054.096 bytes a cero. El caso real recorre páginas
de dos claves, lee agentes y sesiones propios y rechaza un registro propio
corrupto. Las pruebas offline cubren los prefijos canónicos de ambos tipos y
la propagación de errores SQL. Las claves aún atraviesan la conexión y el
número de páginas depende de la distribución física de los datos.

En PostgreSQL 17.4 se ejecutaron también las diez pruebas etiquetadas
`:postgres` de los módulos de Store, sesiones, memoria y recuperación.
Todas pasaron sobre una base nueva con conexión exclusiva por socket Unix.

**2026-11-18 — contabilidad en Eval, sin publicar.** Los informes distinguen
por dimensión cero declarado, subtotal y ausencia de consumo observado.
Se conserva la compatibilidad de los campos numéricos. Comprobado con el
loop de ExAgent y targets de función, respuestas sin uso, timeout, error con
progreso y formateo de resultados antiguos. Las cantidades normalizadas
dependen de la calidad de los datos que suministra el proveedor.

**2026-11-18 — comparación de evaluaciones, sin publicar.** Se reprodujo un
delta global de +0,5 al retirar el único caso fallido manteniendo el mismo
agente. `Report.compare/2` calcula también la variación sobre los casos
compartidos y su cantidad. Cobertura focal: retirada de casos, suites vacías
o disjuntas e intentos fallidos con distinto número de repeticiones.

**2026-11-18 — descubrimiento para operadores, sin publicar.** Una aplicación
autorizada puede listar por estado las ejecuciones de agentes de su namespace
con `Continuation.list_runs/2`. La consulta usa una página física por llamada
y devuelve resúmenes. Si abundan los registros de otros ámbitos, puede haber
páginas vacías con cursor. Verificados los contratos de Store y aprobación y,
en una base PostgreSQL privada, el recorrido con límite uno, dos namespaces,
la localización de la aprobación y su desaparición del filtro al denegar.
No se ha medido la latencia en tablas grandes.

**2026-11-18 — mejoras en el checkout, sin publicar.** Solicitudes de aprobación
desde la Store con herramienta, argumentos e identidad ligada a la revisión.
Una aprobación completa devuelve referencia para reanudar. Las recetas de job y
composición usan esta API. La demo en navegador usa Phoenix LiveView, Oban y
PostgreSQL privado con modelo determinista. Verificado en Chromium: parar BEAM
y PostgreSQL con aprobación pendiente, reiniciar, aprobar, entregar de nuevo el
job; tres jobs completados y una fila de publicación. Una denegación en otra base
terminó con cero filas. Pruebas focales cubren repetición de la misma decisión,
revisión obsoleta, aislamiento de namespace y aprobación parcial. La guía por
tarea verifica offline el constructor y sus perfiles; las observaciones de
proveedores continúan siendo las de la matriz histórica, sin nueva ola live.

La copia fijada a las 19:40 UTC pasó los seis casos del consumidor Phoenix
1.8.15, LiveView 1.2.12 y Oban 2.24.1 con PostgreSQL 17.4. La prueba de
entrega duplicada observó un solo efecto. Tras la caída de una VM durante
otro trabajo, una VM nueva conservó el resultado incierto y evitó repetirlo.

**Release 2.3.0, 2026-11-17:** el usuario pide publicar ya las cuatro
iteraciones post-2.2.4 como versión menor (elige 2.3.0 frente a 2.4.0 para no
dejar hueco). Lock: telemetry 1.4.3 y nimble_pool 1.2.0; `hex.audit` limpio.
Metadatos: `release_workflow_test.py` 17/17 y `release-check v2.3.0 --prepare`
correctos. `./bin/check` con versión y lock finales: 2443 pasan, 31 excluidos; docs, enlaces, TAR 2.3.0 y aislamiento correctos. Publicada: commit/tag `16a9484`, workflow 44125523810 correcto (bytes
públicos y HexDocs verificados); Hex muestra 2.3.0 como última estable.

**Evolución post-2.2.4, cuarta iteración, 2026-11-17 — sin commit, versión ni publicación:**
siguiendo el objetivo de la tercera iteración, se cubren tres huecos frente a
Jido, Pydantic AI, OpenAI Agents SDK y LangGraph (diseño 8.64–8.66):

1. `ExAgent.Memory`: memoria a largo plazo por ámbito (usuario, tenant…) como
   archivos `/memories`, con tool de comandos (view/create/str_replace/insert/
   delete/rename), `preload/3` para inyectarla en las instrucciones, límites
   por archivo/total/número, CAS con reintentos y backends ETS (por defecto) y
   PostgreSQL (`migrate/2`, versiones de secuencia).
2. MCP: `tools/list` sigue `nextCursor` por stdio y HTTP con tope de páginas,
   bucles y duplicados; desaparece `:pagination_unsupported`.
3. `ExAgent.Eval`: casos, evaluadores (`equals`, `contains`, `matches`,
   `tool_called`, `judge`), repeticiones, concurrencia, timeouts, informe con
   latencia/tokens/coste y `Report.compare/2` para regresiones.

Además, el asesor (8.62) ya no tumba el run si falla: devuelve un aviso y
conserva el uso parcial.

**Evidencia:** memoria, 23 tests + 3 contra PostgreSQL 18 real; revisión
independiente con 10 hallazgos corregidos (old_str vacío, escrituras paralelas
desordenadas → tool `:exclusive`, salidas del backend, colisión archivo/
directorio, ámbito que filtraba excepciones, validación de config, escape del
marco de preload, NFC y caracteres invisibles en rutas…). En vivo, DeepSeek V4.1
Flash y Sonnet 5.5 recuerdan entre sesiones y `preload` ahorra la ronda de
lectura. Paginación MCP: 110 tests MCP. Eval: 14 tests; revisión con 12
hallazgos corregidos (evaluador lento que descartaba runs, uso perdido en
fallos, prompt del revisor sin acotar…); en vivo, Flash y Sonnet 100 % tras
dar la transcripción al revisor (p95 9,5 s frente a 2,5 s), control negativo 0 %.
`./bin/check`: 2437 pasan, 31 excluidos (PostgreSQL y proveedores reales, opt-in); formato, compilación estricta, docs y paquete correctos.

**Revisión integral (a petición del usuario, tres revisores independientes:
runtime, módulos nuevos y documentación):** 7 defectos de código corregidos con
test de regresión: una tool con `timeout` propio que atrapa salidas sobrevivía a
su límite si compartía grupo con otra más lenta (ahora `kill_after`); un
validador que hace `exit`/`throw` daba `:execution_failed` en vez de
`:output_validation_failed`; un asesor lento tumbaba el run por `:tool_timeout`
(nueva opción `:timeout`, 120 s, que fija la de la tool y acota la consulta como
deadline); la notificación de un job se perdía si quien esperaba moría; las tools
de jobs fallaban el run con el almacén caído; un `scope` de memoria inválido
copiaba su valor (posibles secretos de `deps`) al error; y un proceso enlazado
que caía en un target de `Eval` tumbaba al llamador. Además: el aprobador de
`Judge` gana `:timeout` (20 s) y documenta que su uso no cuenta en el run y que
corre dentro del timeout de la tool; `Judge.output_validator` acota la respuesta
que envía. Documentación: 11 imprecisiones corregidas (changelog del aprobador,
guía de migración sin el modo `:enabled`, timeout de tool que sí falla el run,
techo de retención `:max_payload_bytes`, `max_tools` solo HTTP, mapa de API para
agentes sin las piezas nuevas…). No se cambió: el error crudo en
`Eval.Result.error`, porque el informe es del desarrollador y sanearlo ocultaría
la causa. `./bin/check` tras la revisión: 2443 pasan, 31 excluidos.

**Aplazado, con causa:** MCP 2026-07-28 (Tasks, resources/prompts) hasta tener
un servidor real que lo use; A2A y agente-como-servidor-MCP por falta de un
consumidor concreto; memoria semántica (embeddings) porque requiere elegir
almacén vectorial y la memoria por archivos cubre el caso común sin dependencias.

**Evolución post-2.2.4, tercera iteración, 2026-11-17 — sin commit, versión ni publicación:**
el usuario pide hacer de ExAgent el paquete de referencia para flujos agénticos
en Elixir, revisar Jido y seguir incorporando lo que aporte. Revisión del
ecosistema Jido (V3 consolida jido/jido_action/jido_signal/jido_ai en `release/v3`,
sin Hex aún; estrategias de razonamiento, routing por turno, cuotas, señales,
workflows durables, memoria, eval, VFS/shell) y de frameworks recientes (OpenAI
Agents SDK, Pydantic AI, Vercel AI SDK, MAF, ADK, MCP 2026-07-28 y Tasks).
Se eligen las ideas con más adopción y encaje (diseño 8.61–8.62):

1. `:output_validators`: comprobaciones de la respuesta final con feedback y
   reintento sobre el camino existente (texto, nativo y tool de salida).
2. `ExAgent.Judge`: revisor de respuestas (PASS/FAIL) y aprobador de tools
   `:ask` (ALLOW/DENY/ASK con escalado humano).
3. `ExAgent.Tool.Advisor`: un modelo rápido consulta a uno más capaz.

**Evidencia:** 19 tests nuevos (13 + 6 regresiones de la revisión
independiente: parser de veredictos que podía aprobar una denegación,
validadores de texto en composiciones durables, respuesta aceptada sin revisar
al agotarse límites/deadline, tarea actual perdida en la transcripción, calls
paralelas del asesor y salida tipada rechazada). MCP: bloques no textuales como
avisos explícitos en stdio y HTTP (diseño 8.63), 117 tests MCP. Live OpenRouter (céntimos): el revisor hace
que DeepSeek V4.1 Flash corrija una respuesta en inglés al español; el
aprobador permite `/tmp` y deniega `/etc/motd`; Flash consulta a Sonnet 5.5 y
el uso se agrega al run. `./bin/check`: 2395/2396, 28 excluidos; el fallo era el
test de contrato que fija las claves de `%ExAgent{}` (falta `output_validators`,
campo aditivo anotado en Migration) y pasa tras actualizarlo. Al probar la
iteración siguiente se vio que un fallo del asesor devolvía `{:error, _}` y
tumbaba el run; ahora el agente recibe un aviso y continúa (test de regresión).

**Descartado o aplazado con causa:** se atribuyó Retry-After a ReqLLM 1.30.
La prueba del 18 de noviembre matiza esa decisión para ExAgent, que configura
`max_retries: 0` en el backend y gestiona sus propios intentos. En esta fecha,
la normalización de errores de ventana de contexto y el coste reportado por
proveedor están en ReqLLM main sin publicar (esperar a la versión stock);
estrategias de razonamiento por prompt aportan poco con modelos de reasoning;
MCP 2026-07-28 cambia el binding persistido y requiere su propio diseño.

**Evolución post-2.2.4, segunda iteración, 2026-11-17 — sin commit, versión ni publicación:**
el usuario pide otra iteración si aporta al producto. Se eligen dos huecos frente
a los harnesses actuales (diseño 8.59–8.60, changelog Unreleased, guías
runtime/tools/MCP/soporte, grupos de módulos en `mix.exs`):

1. `ExAgent.Jobs`: tools y sub-agentes en segundo plano con `job_id` inmediato,
   `job_status`/`wait_job`/`cancel_job` y aviso opcional al Server como turno
   nuevo; acotado y volátil.
2. `Tool.Search`: catálogo de tools diferido tras `search_tools`; lo cargado se
   deriva de la historia con orden estable entre pasos y runs.

**Evidencia:** 18 tests nuevos (13 Jobs, 5 Search). Una revisión independiente
encontró 7 defectos confirmados; corregidos con regresión: resultado no
codificable que tumbaba el store y sus jobs (ahora se convierte en el proceso
del job), aviso duplicado tras `wait_job`, `seconds` float que fallaba el run,
Search sin cargar tools si `OutputLimit` recortaba el resultado (se recalcula
desde la consulta), tools exclusivas en segundo plano (rechazadas; se respeta su
`timeout`), error de sub-agente con su conversación (sólo razón) y `false` como
resultado. La salida en el aviso va etiquetada como datos y escapada. Live OpenRouter (céntimos),
25 tools diferidas + 1 normal, tarea que necesita dos de ellas: DeepSeek V4.1
Flash y Sonnet 5.5 buscan solos, cargan las tools correctas y responden bien;
tokens de entrada frente a ofrecer las 26 tools: 4.879 vs 7.196 (DeepSeek) y
3.563 vs 10.905 (Sonnet). En una ejecución previa la línea base de DeepSeek con
las 26 tools falló una vez con `invalid_tool_arguments`. Jobs + Server: ambos
modelos responden al momento en el turno 1 y el aviso abre un turno 2 que
informa del resultado del crawl.

`bin/check` completo tras las correcciones: 2.374 pruebas / 0 fallos /
28 exclusiones; formato, probes, docs, paquete y aislamiento correctos.

**Límites:** búsqueda por palabras, no semántica; jobs sin persistencia ni
límites del run que los arranca; el aviso al Server llega con rol de usuario y
su contenido sigue sin ser confiable.

**Evolución post-2.2.4 en el checkout, 2026-11-16 — sin commit, versión ni publicación:**
el usuario delega de forma autónoma evolucionar ExAgent con lo aprendido del
harness de DeepSeek y del mercado reciente, decidiendo con pruebas. Unidades
implementadas (diseño 8.55–8.58, changelog Unreleased, guías tools/modelos/soporte):

1. `reasoning_mode: :enabled` + `reasoning_effort` en el perfil OpenRouter: tools
   con modelos de reasoning obligatorio (Claude 5.x) u opcional; reenvío stock
   de `reasoning_details` firmados; `tool_choice` forzado → `auto`.
2. `Compaction.Memo`: reutiliza/fusiona resúmenes por posiciones+digest, también
   entre turnos de usuario (loop de prueba: 5 → ≤2 llamadas al resumidor).
3. `timeout`/`concurrency` por `ExAgent.Tool`: exclusivas como barrera; timeouts
   distintos siguen en paralelo.
4. Capabilities `Tool.OutputLimit` (cabeza/cola + `on_truncate`) y
   `Tool.RepeatGuard` (nota estable en proyección ante calls idénticas).

**Evidencia:** 35 tests nuevos en cinco archivos, más los 75 previos de
compaction. Una revisión independiente del delta encontró 8 puntos; corregidos
con regresión: precedencia `and`/`&&` que rompía historia sin continuation en
modos sin reasoning (alto), timeouts distintos que serializaban, memo que fallaba
en cada turno nuevo y hint que excedía `max_bytes`. Documentados como límites:
aprobación pendiente no retiene calls posteriores, timeout por tool en resume
usa la definición actual, registros persistidos pueden contener el resultado
completo o la nota. Probe documental 19/19. Live OpenRouter (coste de céntimos):
Sonnet 5.5 y DeepSeek V4.1 Flash en texto, Ecto tipado, `on_max_steps: :final`,
streaming, Server multi-turno y roundtrip JSON; firmas Sonnet reenviadas.
RepeatGuard: Sonnet paró tras la nota en la 4.ª request sin 400 por reasoning
firmado; DeepSeek siguió la orden del usuario con notas estables. OutputLimit:
log de 3.000 líneas recortado a 2 KB y ambos modelos leen `exit_code=73` de la cola.
`bin/check` completo: 2.356 pruebas / 0 fallos / 28 exclusiones, formato,
probes, docs, paquete y aislamiento correctos. Un primer intento con la carga
del servidor alta (media de 15) tuvo 9 fallos temporales en pruebas con
timeouts y VMs nuevas; los 9 pasan al repetirse aislados y en la segunda
ejecución completa.

**Límites observados:** una ejecución Sonnet sin upstream fijado devolvió
una vez `invalid_tool_arguments` (13+ repeticiones posteriores correctas): fijar
proveedor. Compaction puede chocar con proveedores que validan prefijos firmados.
Stream conserva `max_tokens` ≤ 4096 incluyendo reasoning.

**Release 2.2.4 autorizada 2026-11-16 — publicada y verificada:**
el usuario solicita publicar un patch después de verificar el refresh. Se actualizan ReqLLM
1.30, JSV 0.27, Ecto 3.14.3, LLMDB 2026.11.2, Zoi 0.19, NimbleOptions 1.2
y SSLVerifyFun 1.1.9. Los mínimos publicados de ReqLLM/JSV/Ecto se alinean con
el backend y las correcciones de seguridad; sin overrides para gproc/IDNA.
No cambia el runtime de ExAgent; se añade una regresión de regex indeterminada
antes de efectos y se alinean los probes de versión. Pasan 235 focales,
`hex.audit` y las nueve fases de `bin/check`: 2.321 pruebas / 0 fallos /
28 exclusiones, 1.991,4 s de suite; docs, enlaces y TAR/aislamiento correctos.
Cinco consumidores sin lock pasan 40 contratos en 1.18/1.20 y las 27 pruebas
de validación pasan también contra el paquete instalado en 1.18. El diagnóstico
estricto de consumidores conserva warnings stock TOML/WebSockex/gproc. Los
102 archivos de biblioteca/manifiesto coinciden; el cierre documental regenera
el TAR sin repetir las pruebas funcionales.
El catálogo retira modelos y cambia metadata; se documenta la migración sin
relajar bindings. Se alinean versión y notas para 2.2.4: 34 guards, 19 ejemplos,
compilación dev/test, metadatos/formato, docs/enlaces y TAR/aislamiento pasan.
El manifiesto sólo cambia versión y conserva las 101 fuentes de biblioteca,
tests y lock aceptados; no se repite la suite completa por metadatos/prosa.
El commit/tag de release es `d02aaef`, integrado en main antes del tag.
El [workflow 43944394382](https://github.com/akorda-software/exagent/actions/runs/43944394382)
termina success: Hex y HexDocs 2.2.4 están disponibles, el TAR público coincide
con el artefacto remoto y sus 186 contenidos con el paquete local. Los metadatos
entre hosts difieren en orden/modos de archivo; el recibo conserva el diagnóstico.
La lectura de siete recursos documentales y la guía de instalación confirma
el contenido publicado. No cambia ninguna aplicación consumidora ni se mueve el tag
al registrar el cierre.
Evidencia y límites en [dependencias](../../development/dependencies.md).

**Release 2.2.3 autorizada 2026-10-28 — publicada:** actualizar todas las
dependencias compatibles y publicar el siguiente patch. El resolver actualiza
LLMDB 2026.10.7 y Splode 0.3.3; Zoi/gproc conservan sus restricciones upstream.
No cambia el runtime de ExAgent. Se documenta el refresh del catálogo y la
actualización del lock de consumidores. Pasan 76 focales, `hex.audit`, 2.320
pruebas completas (28 exclusiones) y 16 contratos de consumidores mínimos
1.18/1.20. Se corrige un falso positivo documental sobre el slug de un modelo;
docs, enlaces, TAR y aislamiento cierran en verde. No cambia la fuente
verificada ni se repite la suite. Tag/main `e3b1ede`; el
[workflow 40757072163](https://github.com/akorda-software/exagent/actions/runs/40757072163)
termina success. Hex y HexDocs 2.2.3 están disponibles; el TAR público coincide
con el artefacto remoto y sus 186 contenidos con el paquete final local.
No hay llamadas pagadas ni cambios en aplicaciones consumidoras. Evidencia y
limitaciones en [dependencias](../../development/dependencies.md).

**Release 2.2.2 autorizada 2026-10-23 — publicada:** el usuario pide
revisar dependencias, adaptar lo necesario y publicar el siguiente patch. Hex
confirma 2.2.1 como base. Se actualizan ReqLLM 1.29 (mínimo público), LLMDB
2026.10.6 y TLS 1.36; Zoi y gproc conservan constraints upstream. El advisory
WebSocket de ReqLLM motiva superar la retención previa del catálogo; se explican
los modelos retirados y la alternativa pública de specs explícitas. Se incluyen
las tres correcciones ya verificadas abajo. La publicación seguirá el flujo
main/tag/release GitHub → Hex, con lectura de bytes y docs; no hay llamadas
pagadas ni modificación de aplicaciones consumidoras.

Una revisión independiente del delta de dependencias no encuentra hallazgos.
Se adapta la integración a defaults implícitos de ReqLLM (rechazo antes de IO y
binding) y a su proyección Text de JSON en streaming. `bin/check` pasa las nueve
fases: **2.320 pruebas / 0 fallos / 28 exclusiones**, 2.016,6s; docs/enlaces y
TAR/aislamiento pasan. Cinco consumidores sin lock de entrada suman **40/40
contratos** (cuatro grafos en 1.20/OTP29 y mínimo en 1.18/OTP28); el diagnóstico
estricto conserva warnings externos de TOML/WebSockex, sin warnings de ExAgent.
Hex audit limpio; 43 dependencias actuales y dos bloqueadas por sus padres.
Evidencia en `.exagent-local/release-2.2.2/` y
`.exagent-local/checks/20261023T180415Z-1495710/`. El cierre de prosa no cambia
las fuentes verificadas ni repite las suites. No hay nueva cualificación live.

Tag/main de release `0cb3f53`, [GitHub v2.2.2](https://github.com/akorda-software/exagent/releases/tag/v2.2.2).
El [workflow 40005287814](https://github.com/akorda-software/exagent/actions/runs/40005287814)
termina success; [Hex](https://hex.pm/packages/exagent/2.2.2) sirve la release
activa con ReqLLM `~> 1.29.0` y [HexDocs](https://hexdocs.pm/exagent/2.2.2/)
responde. El TAR público coincide byte a byte con el artefacto remoto; sus 186
contenidos coinciden con el TAR final local. Recibo en dependencias y evidencia
local `publication.json`. Este cierre documental posterior no mueve el tag ni
modifica el paquete publicado.

**Corrección autorizada 2026-10-23 — tres hallazgos resueltos sobre 2.2.1
(`6410024`):** tras la revisión solicitada, el usuario pide corregir los tres
defectos reproducidos. Dos implementadores cubren Fallback y enums; el padre
cubre ETS, integración y documentación. No hay segunda revisión independiente.

- **P1, arranque en varios nodos:** el owner ETS deja de usar un nombre global
  compartido que impedía arrancar el segundo nodo. Su registro local permite
  arrancar nodos ya conectados y conectar nodos en ejecución sin perder owners
  ni snapshots. Dos regresiones con VMs locales verifican ambos órdenes y la
  independencia de los datos. ETS conserva su condición local y efímera.
- **P2, continuación con Fallback:** un historial válido del respaldo ya no
  aborta al intentar el primario incompatible. La selección omite únicamente
  `:continuation_target_mismatch` detectado antes de IO y mantiene el resto de
  errores. Historial real serializado continúa por HTTP/SSE stock. El test
  anterior, que sólo comparaba errores, pasa a ser un negativo explícito de
  descriptor incompleto; los nuevos casos comprueban ejecución y ausencia de IO
  del modelo omitido.
- **P2, Ecto.Enum con almacenamiento entero:** el schema anuncia números reales
  en lugar de strings numéricas que Ecto rechaza. Inclusión/exclusión usa el mismo
  vocabulario; los mappings string se conservan. Se descartó anunciar siempre
  nombres porque los mappings cruzados válidos pueden resolver a otro miembro.
  Regresiones verifican constraints y loop tool/native sin reintentos.

Verificación de las correcciones: 78 focales pasan; una integración de 295
pruebas pasa en 161,4s con warnings-as-errors, incluyendo esas regresiones,
persistencia, aprobación/continuación, delegación/Flow y adaptadores. Formato,
ExDoc estricto y whitespace pasan; los hashes finales coinciden con las fuentes
verificadas. No se suman
ambos lotes como casos únicos. La revisión previa conservaba 380 pases sobre
la base sin corregir; su lote interrumpido sin resultado no se contabiliza.
Las reproducciones originales y el negativo de symlinks ocultos descartado
permanecen en `.exagent-local/review-20261023/`, junto al log de integración y
hashes de fuentes/tests. Tooling aislado Elixir1.20/OTP29, offline, sin suite
completa ni cualificación de proveedores/PostgreSQL reales. Changelog, diseño y
guías recogen el impacto de schemas/fingerprints; sin migración automática de
continuaciones afectadas. Sin bump, publicación, commit ni cambios en consumidores.

**Publicación 2.2.1 autorizada 2026-10-18:** el usuario elige patch, no minor.
Se eleva el mínimo JSV a `~> 0.26.1` para consumidores Hex y se alinean versión,
changelog y guías. `lib/` y el lock de la suite aceptada permanecen idénticos;
guards, focales y paquete se verifican sin repetir la suite completa por metadatos:
17 guards, 95 focales, 19 casos documentados y docs/TAR/aislamiento pasan.
Consumidor nuevo sin lock: 8/8 contratos, con JSV 0.26.1 y LLMDB 2026.10.5;
diagnóstico estricto rojo por warnings upstream, sin ampliar aceptación del catálogo.
Commit/push/tag/release GitHub → Hex autorizados; el resultado remoto y la lectura
pública acreditan disponibilidad. No se modifican aplicaciones consumidoras.

**Dependencias 2026-10-18 — compatibilidad de producción:** revisados los 45
paquetes contra Hex. JSV pasa de 0.26.0 a 0.26.1 en el lock, con regresión de
formatos para ambos dialectos (26/26 antes del update; 95 focales después). Se conserva LLMDB
2026.10.3: el probe con 2026.10.5 reproduce pérdida de precios/límites/capabilities
para dos specs existentes y el snapshot elimina 17 modelos. Gproc sigue bloqueado
por grpcbox. Manifiesto, runtime y versión 2.2.0 intactos; sin publicación ni cambios
en aplicaciones consumidoras. `bin/check` pasa: 2.307 pruebas, 28 exclusiones,
docs/enlaces/TAR/aislamiento; Hex audit sin advisories. Consumidor mínimo: 8/8
contratos tras corregir el pin obsoleto de la fixture, diagnóstico estricto exit 1
por warnings upstream. Límites y logs en [dependencias](../../development/dependencies.md).

**v2.2.0 preparada 2026-10-12 — reintentos, respaldo, caché, multimodal y
cierre en `max_steps`:** a petición del usuario, tras comparar frameworks de
agentes, cuatro features aditivas (sin evals). Se añaden
`ExAgent.Models.Fallback`, `foreign_history: :portable` y `prompt_cache` en
`Models.ReqLLM` (`req_llm_prompt_cache.ex` aparte), prompts como lista de partes
(`file` para PDF) y `on_max_steps: :final`. Campos nuevos con valor por defecto:
`ModelRequestParameters.final_step`/`deadline` y `RequestError.transport`.
Dependencias: ReqLLM 1.28, llm_db 2026.10.3, decimal 3.2.0. Esto cierra la idea
de cierre forzado al agotar `max_steps` que quedaba pendiente en 2.1.0.
Decisión en diseño «Reintentos, respaldo, caché, multimodal y cierre en
`max_steps`». Evidencia offline:
- una revisión independiente: siete bugs confirmados corregidos (reanudación
  con respaldo, guarda del paso final tras recuperación, partes struct, calidad
  contable, reintento de transporte, semántica del timeout y aviso del paso
  final como mensaje de usuario), cada uno con test; el precio de un
  `estimate_cost` explícito con `Fallback` queda documentado como limitación;
- subconjunto adaptador/continuaciones: 611 pases (antes de la revisión);
  focales tras los arreglos: 55 + 27 pases;
- `bin/check`: suite con semilla 37556, 2.305/2.306 y 28 excluidos. El único
  fallo fijaba la lista de campos de `%ExAgent{}` sin `on_max_steps`; se añadió
  el campo y ese archivo pasa 5/5. Después pasan formato, docs, enlaces, TAR e
  aislamiento del paquete. El test sensible a carga de `ReqLLMBridgeTest` pasó.

Consumidor `exAgentTest/chat_app`: ReqLLM 1.28 y guarda live a 1.28.0, nueva
suite `features` (casos 32–35: caída del proveedor con respaldo e historial
portable, caché de una política larga, cierre en `max_steps`, ticket PNG y
factura PDF en un prompt) con su ledger de 40 admisiones. `mix precommit`
offline: 22 pases y 35 casos live excluidos. E2E reales (artefactos en
`/tmp/e2e-v220`, misma huella de fuentes en todas las olas):
- Luna: features 4/4, smoke 23/23, skills 4/4, complex 4/4; complex offline
  4/4. El primer intento del caso 35 falló por un patrón del propio test (la
  petición guardada incluye también la parte de sistema); corregido el oráculo,
  pasa en una ola aparte.
- DeepSeek: features 4/4; smoke 22/23 (falla 23, como en 2.1.0); skills 2/4
  (28 por una petición en que el modelo devuelve razonamiento con el modo
  `none` y la guarda existente lo rechaza; 31 como en 2.1.0); complex 3/4 (24
  falla en la primera ola y pasa al repetirlo; 27 falla igual que 24: la etapa
  que copia `{"amount":7}` no produce JSON válido para el mapper).
- Las cuatro features nuevas pasan con ambos modelos. El caso 33 confirma
  caché real: 1265/1315 tokens cacheados (Luna) y 1280/1280 (DeepSeek) en los
  turnos 2 y 3. La decodificación de razonamiento de OpenAI Chat no cambia
  entre ReqLLM 1.27 y 1.28 (diff de fuentes), así que los fallos de DeepSeek se
  atribuyen al modelo, no a esta versión.

Versión 2.2.0 (mix.exs, changelog, guías de instalación). Tras el cambio pasan
espacios, formato, `release_workflow_test`, `release-check v2.2.0 --prepare`,
harness, docs, enlaces, TAR e aislamiento. El usuario pidió commit, push y
publicación en Hex mediante la release de GitHub.

**Dependencias 2026-10-08 para v2.1.0:** ReqLLM 1.27, jsv 0.26, llm_db
2026.10.0, req 0.7.5 y makeup 1.2.3; gproc fijado upstream. Resultados:
- `bin/check`: 2.283 pases y 28 excluidos.
- E2E real con Luna: smoke 23/23 y skills 4/4.
- E2E real con DeepSeek: smoke 20/23. Los casos 08, 09 y 23 se reproducen
  igual con 1.26 y se atribuyen al modelo o a la ruta. Skills 3/4.

Ver diseño «Actualización de dependencias para v2.1.0».

**v2.1.0 preparada 2026-10-07 — skills bajo demanda:** a petición del usuario,
carga progresiva de skills (formato Agent Skills `SKILL.md`) sin romper contratos.
Se añaden `ExAgent.Skill`, `ExAgent.Skills`, `ExAgent.Skills.Gate`, `ExAgent.Skills.Restore` y la
opción `ExAgent.new(skills:)`. Decisión en diseño «Skills cargadas bajo demanda»,
guía `guides/skills.md` y changelog 2.1.0. La evidencia está en el informe de cierre
de esta unidad. Evidencia:
- 40 tests focales de skills;
- `bin/check` completo: 2.283 pases y 28 excluidos;
- 392 de 400 `SKILL.md` reales leídos;
- tres revisiones independientes, la segunda y la tercera pedidas por el usuario.

E2E real `exAgentTest/chat_app` suite `skills`:
- Luna: 4/4. El caso 31 necesitó una segunda ola tras añadir diagnóstico.
- DeepSeek: 3/4. En el caso 31 respondió a una petición sin cargar ninguna skill.

Sin tag, publicación ni commit. Límites: catálogo fijado al
construir el agente, subconjunto YAML sin dependencia y nombres según la regla
Agent Skills. Futuro posible: cierre forzado con el tool de salida al agotar
`max_steps` (idea observada en kumoss), pendiente de decisión del usuario.

**Publicado 2026-10-04:** v2.0.0 corresponde a main/tag `57c43a7`.
GitHub Actions run37195029263 termina success; Hex sirve el TAR exacto del
artefacto remoto, activo y con docs. Sus175 contenidos coinciden con el tag;
SHA256 `c0402a9146b84d1e6f4a2fc04069502aa99e67e43809ccb1b8aca844a2d3be5d`.
El [recibo de publicación](../orchestration/2026-10-01-v2-codex/RELEASE-PUBLICATION.md)
distingue publicación de la aceptación runtime previa y del TAR local distinto.
El usuario pide ahora manual público sin roadmap ni historia de implementación:
se excluyen esos registros de ExDoc, se alinean las guías y se prepara actualización
sólo de docs. R9 sigue cerrada; runtime/dependencias permanecen los publicados.

**Manual publicado 2026-10-04:** docs-only desde main1fe5e00, run37200325267
success y checksum del paquete intacto.19casos documentados y17guards pasan;
102HTML/100Markdown/100EPUB locales sin enlaces rotos. Lectura de202entradas
públicas conserva texto/estructura y sólo muestra las transformaciones nofollow/
analytics de HexDocs. Roadmap, planes y recibos fuera de la navegación pública.
Ver [recibo](../orchestration/2026-10-01-v2-codex/DOCUMENTATION-PUBLICATION.md).
Sin nueva aceptación runtime/cloud/SQL ni pendiente de publicar esta v2.

**Publicación autorizada2026-10-04:** cambios integrados en mainf4dc6ca, árbol
limpio; HEX_API_KEY guardada y workflow activo. El usuario pide lanzar v2 y
comprobar el envío real. Se alinean los docs antes del tag; la disponibilidad
se acreditará por el job y lectura del TAR/documentación públicos, no por la clave.

**Delta de consumidor 2026-10-04 — vista previa de argumentos de tools:**
evento opt-in `tool_call_delta` y `ModelRequestParameters.tool_call_deltas`
para que una UI muestre la salida estructurada mientras se genera. Aditivo,
sin publicar ni subir versión; producción de los consumidores sigue en 2.0.0.

**Delta de consumidor2026-10-04 — causa de cortes conservada:** una Response
incompleta de6–8KiB, válida dentro de P, excedía el límite4KiB al copiarse
también en RequestError y ocultaba length/content_filter. Ahora sólo esa copia
se omite con marker; pending_response/contabilidad siguen separados del
historial ejecutable, con control arbitrario y límites intactos. Cinco nuevas,
rojo39/42 y26/27 por cifra del negativo, verde ampliado102 en11,8 s y58 runtime
aparte en0,6 s. Dragonex23 focales en3,8 s preservan inventario pagado al retry.
19447/52 conserva la entrega fallida original; no acredita corrección live.
El FULL2235 anterior sigue fechado; sin rerun R9, release, bump o publicación.
Ver diseño «Causa de errores Model» y changelog2.0.0; este delta precede al lanzamiento.

**Integración directa2026-10-04:** el usuario pide llevar todo a `main` y trabajar
sin PR obligatoria. La preparación2.0.0/workflow ya está en main y la PR1 figura
integrada automáticamente. Los deltas de envelope y retención pasan juntos
159pruebas offline sobre copia aislada en14,3s, exit0. Publicar una release
estable dispara Hex; push a main sólo actualiza fuentes. La clave se configura
después y el usuario autoriza el lanzamiento. Sin nueva ola paid/cloud/SQL ni R9.

**Delta de consumidor 2026-10-04:** guía única de envelope en el Context backend
para tools cualificadas, sin cambiar caller/history/schema/codec/guards.
ReqLLM stock buffered/stream devolvía parámetros planos en un diálogo
DeepSeek 4.1/Decart de Dragonex. 131 focales pasan; consulta real 21→28 con
testimonio atribuido y cero retries de argumentos. Es evidencia acotada:
FULL 2235 sigue siendo la referencia anterior a este delta. Sin nuevo R9,
release, version bump o publicación. Ver diseño «Guía del envelope» y changelog2.0.

**Preparación de publicación2026-10-03:** versión2.0.0 y documentación de entrada
alineadas. Workflow de GitHub para releases estables, preview manual sin secretos
y guard de tag/versión/changelog/main; suites largas siguen locales. El usuario
acepta la deuda de warnings externa sin modificar upstream. Publicación diferida
a la siguiente sesión: entonces quedaban HEX_API_KEY e integración/tag/release.
No tag ni publicación en este checkpoint. [Procedimiento](../../development/releasing.md).
17guards Git/loopback y18casos documentados pasan; compile dev/test, ExDoc,
enlaces y TAR/aislamiento pasan. Consumidor nuevo2.0.0:8contratos pasan;
diagnóstico agregado exit1 por38warnings upstream.94fuentes lib/lock intactos.
Ver [recibo de preparación](https://github.com/akorda-software/exagent/blob/codex/v2-candidate-029/docs/orchestration/2026-10-01-v2-codex/RELEASE-PREPARATION.md).

**Cierre solicitado2026-10-03:** Dragonex se integra con routing ligado al primer
request/historial y validación de policy/bindings Session antes del codec. Métricas
opt-in por API0.6 pública y HTTP por VM propia implementados; tracer default sigue
el SDK vivo tras restart.194 focales pasan en1.18;193 antes del arreglo de cache en
1.20 y53 afectados después. FULL1.20 pasa2235/0/28 en2001.6s. Bin/check sale1 en
ExDoc por un enlace callback sin c:; corrección sólo de prosa pasa generación
estricta/enlaces, sin rerun FULL. Cinco grafos del TAR pasan38contratos funcionales;
identidad/controles del artefacto final quedan en el recibo de cierre.
MiMo sigue cerrado; warnings estrictos requieren releases upstream compatibles.
No publicación ni reapertura R9. Ver design8.53–8.54 y
[recibo](https://github.com/akorda-software/exagent/blob/codex/v2-candidate-029/docs/orchestration/2026-10-01-v2-codex/OPERATIONAL-CLOSURE.md).

**Actualización2026-10-03:** implementación v2 activada por el usuario; R6/R7
implementados en los perfiles acotados y mínimo R1 cualificado mediante G2 real.
Candidata común con pruebas locales, SQL, consumidores, frameworks, SDK y carga.
Langfuse G4 aceptado en la sesión autenticada autorizada; la revisión única R9
está cerrada. El usuario amplió el alcance el2026-10-02: Opik debe tener el mismo
nivel de validación nativa/API/UI. Ambos pasan nativo/API33/33 y UI12casos/248attrs
en el perfil A10 finito. CI run02 falla en las suites completas; las correcciones
causales están comiteadas. Run03 pasa ambas suites completas:2176pases/0fallos/
28excl por runtime, exit0; diagnóstico strictdeps rojo upstream. Guards intactos.
Fuente única de
estado y orden de trabajo. El [alcance](release-scope.md) define producto/garantías;
la [matriz de aceptación](production-acceptance.md) define cómo se demuestran.
El relevo vigente está en `docs/prompts/continue-native.md`; los anteriores
conservan contexto fechado. Su lectura como contexto no amplía un encargo.

**Entrada vigente2026-10-02:** `docs/prompts/continue-native.md` (sólo checkout)
y [flujo simplificado](../../development/execution-flow.md). Los siguientes hitos fechados conservan
evidencia, no reactivan investigaciones, revisiones ni probes del padre ya cerrados.

**Operación prolongada,2026-10-03 — pulido solicitado:** Maintenance opt-in con
TTL/cadencia explícitos, stats numéricas y scope del bridge; no SDK/attach ocultos.
32 owner deaths HTTP/SSE y4 sanos verifican cierre/tracking sin borrar peticiones
que duran menos que TTL. Presupuesto de reinicios0/1, muerte idle y errores normales
probados. Control OTLP con presupuesto0 limita perfiles a1 y conserva socket vivo;
no fix de cleanup upstream. Copia aislada94casos por runtime1.18/28 y1.20/29;
FULL1.20:2208/0/28,1995.2s; bin/check9fases0 en2035.684s. Cuatro consumidores
32contratos pasan. Oráculo actualizado a8casos tras añadir el child; regresión4/4
separada del FULL, siete-casos previo y strictdeps rojo conservados.
Stock ReqLLM metrics espera get_meter/3 y record/4; experimental0.6 publica1–2/5,
no aceptación de métricas. Runtime aditivo: child y opción/default infinity/stats;
snapshots/guards/lock intactos, sin paid/cloud/SQL/R9 nuevos.
[Guía](../../development/known-limits.md) y [recibo](https://github.com/akorda-software/exagent/blob/codex/v2-candidate-029/docs/orchestration/2026-10-01-v2-codex/OBSERVABILITY-LIFECYCLE.md).

**Límites conocidos,2026-10-03 — tratamiento solicitado:** NativeReceipt expresa
merchant/currency required; demo parcial intacta, mismo prompt/oráculo y retries0.
Final08 pasa por modelo; reversal nullable DeepSeek reproduce null. Cinco controles
nuevos/5requests/USD0.125reserva, smoke Luna53/DeepSeek57 sin reset/refund.
Precommit20/0/27excl;52inputs consumer idénticos a la copia probada;95inputs
lib/config/Mix/lock raíz coincidían antes de añadir la guía a ExDoc.
Cobertura reutilizada27/27 por modelo; no ola completa ni fiabilidad universal.
Warnings stock categorizados: TOML15charlists/4tipos, WebSockex19pins y gproc9OTP.
TOMLfix mergeado sin release; gproc1.3 publicado pero grpcbox exige1.2; no actualización
compatible que deje limpio el grafo. Strictdeps sigue rojo, sin waiver/fork/override.
[Guía](../../development/known-limits.md) y [recibo](https://github.com/akorda-software/exagent/blob/codex/v2-candidate-029/docs/orchestration/2026-10-01-v2-codex/KNOWN-LIMITS.md).
Lib/config/lock intactos; sólo docs/ExDoc config en raíz. Sin bump/Hex/R9 nueva.

**Alineación final,2026-10-03 — revisión del owner solicitada:** corregidas
contradicciones de TestModel/script/type, contadores/identidad runtime, enlaces
API a1.x y pendientes obsoletos C7/SQL/Langfuse/Opik. Ejemplo de agotamiento prueba
un efecto confirmado y partial fallido;18casos documentales pasan por runtime y
146críticos nuevos pasan. AST ejecutable y seis chunks runtime TestModel idénticos;
no nueva suite FULL ni aceptación externa por este delta. Ver
[recibo](https://github.com/akorda-software/exagent/blob/codex/v2-candidate-029/docs/orchestration/2026-10-01-v2-codex/RELEASE-READINESS.md).
R9 permanece cerrada; strictdeps y DeepSeek08 conservan sus límites. Sin bump/Hex.

**Ownership OTel,2026-10-03 — combinación autorizada e implementada:** tras la
evaluación original37fed28 el usuario elige ExAgent productor y autoriza el reparto.
Bridge host opt-in por Adapter público stock: enriquece el span Model con IDs/
endpoint/request opts/TTFC, sin otro span ni cambiar accounting/status/contenido;
standalone conserva callbacks stock. Conflicto/duplicado rechaza antes de IO,
raw global no supera metadata-only. Los 21 controles están incluidos en 146
focales que pasan en ambos runtimes con fuentes idénticas: concurrencia, sampler,
tracer nombrado, pricing único, owner death y prune público. Rutina local 1.20:
nueve fases exit 0, FULL2198/0/28; cuatro grafos limpios/28 contratos pasan,
strictdeps rojo por TOML/WebSockex/gproc. Mantener límite TTL del tracking upstream
y ausencia de métricas en API1.5/SDK1.7. Ver [reparto](backend-evaluation.md#reqllm-and-exagent-instrumentation-ownership)
y [recibo](https://github.com/akorda-software/exagent/blob/codex/v2-candidate-029/docs/orchestration/2026-10-01-v2-codex/OBSERVABILITY-COMBINATION.md).
Sin lock/versión/publicación/consumidor nuevos ni reapertura R9.

**E2E complejos,2026-10-03 — cuatro casos aceptados por modelo:** encargo explícito
de tres combinaciones y un recorrido completo. Casos24–27: seis etapas tipadas
con aprobación; paralelo con doble delegación y fallo collect; efecto sin ACK
con VM nueva/lease real/recovery uncertain; y memoria/Session/busy-abort/paralelo/
delegación/dos aprobaciones/reinicio PostgreSQL/archivo/streaming. TestModel pasa
los cuatro, con rojos de montaje conservados; Luna y DeepSeek aceptan4/4,46requests/
15efectos por modelo. Copia Session más explícita tras rojo DeepSeek27; control27
pasa en ambos sin cambiar oráculos. Ledgers complex nuevos70/53admisiones y
USD1.75/1.325reservado, factura null; los smoke anteriores quedan intactos.
Nueve grupos/clusters cerrados, precommit17/0/27excl. Runtime94files/lock raíz
idénticos; consumidor52fuentes ejecutables coinciden con los bytes probados.
Cobertura conjunta27/27Luna y26/27DeepSeek;08nativo sigue rojo. No una ola única
27/27 ni nueva aceptación universal. Ver [guía](../../development/real-consumer-e2e.md) y
[recibo](https://github.com/akorda-software/exagent/blob/codex/v2-candidate-029/docs/orchestration/2026-10-01-v2-codex/E2E-COMPLEX.md).
Sin nueva revisión R9 ni rerun FULL/G2/G3/cloud; sin bump/tag/Hex.

**E2E smoke de modelos, 2026-10-03 — comparación cerrada con limitación:** el usuario
selecciona GPT-6-Luna y DeepSeek V4.1 Flash. La app hermana tiene 23 casos por
modelo: Luna acepta 23; DeepSeek 22, con ticket JSON nativo sin merchant/currency
correctos en dos intentos. No se acepta ese caso ni el perfil nativo completo.
Cinco casos nuevos: deny sin efecto, error de tool sin replay, busy/abort con
cleanup, límite antes de otro Model IO y Composition+C7 sin repetir extracción.
Controles de copia literal y oráculo exacto pasan; falsos positivos anteriores
quedan conservados. Precommit consumer 17/0/23 excl. Ledgers separados 51/54
admisiones y USD1.275/1.35 reservado, factura null. ReqLLM1.26/Chat/none,
sin fallback ni cambios de lib/lock raíz. Ver [matriz](../../development/real-consumer-e2e.md) y
[recibo](https://github.com/akorda-software/exagent/blob/codex/v2-candidate-029/docs/orchestration/2026-10-01-v2-codex/E2E-MODELS.md).
R9 cerrada; no revisión nueva ni repetición de FULL/SQL/cloud por este delta.

**Dependencias,2026-10-03 — verificación cerrada:** petición explícita del usuario;
43 paquetes raíz consultados con Hex oficial,11 upgrades estables compatibles.
42 últimas estables y gproc1.2 bloqueado por grpcbox~>1.2.0, sin override.
Finch0.24/Mint1.11/HPAX1.1 juntos; JSV0.25/Texture2, Ecto3.14.2/Zoi0.18.11,
exporter test1.11 y ExDoc0.40.4/parser/lexer. Guards y contratos conservados.
76 schema/output/MCP y7OTLP pasan, bool_value corregido upstream. FULL ambos
runtimes:2.177 pases/0fallos/28excl;1.20 en2.007,4s y1.18 en2.024,7s.
bin/check nueve fases exit0,2.073,45s. PG17.4 nuevo14fases/cleanup;8grafos
limpios56contratos/46comandos exit0; strictdeps sigue rojo. G2 conserva12pases
iniciales y fallo de estímulo stop/refusal; dos controles length sync/stream pasan
tras cambiar sólo prompt,14escenarios cubiertos/18admisiones/3efectos/USD0.45
reservado. No afirmar ola única14/14. App/frameworks/cloud mantienen recibos
anteriores, sin nueva ola ni cambios originales. Tabla completa y fuentes en
[dependencias](../../development/dependencies.md); [recibo](https://github.com/akorda-software/exagent/blob/codex/v2-candidate-029/docs/orchestration/2026-10-01-v2-codex/DEPENDENCIES.md).
No sustituir FULL118 rojo de ReqLLM anterior. Sin bump/tag/Hex ni revisión nueva.

**ReqLLM 1.26, 2026-10-02 — verificación cerrada:** solicitud explícita del usuario;
el lock actualiza sólo ReqLLM 1.26.0 y llm_db 2026.9.8 requerido. La caracterización
Anthropic comprueba el bloque público preservado, guard thinking sin IO y rechazo
del contenido sin continuación cualificada. Nueva regresión de cache read/write;
19 focales pasan. Accounting, codecs y guards conservados. G2 nuevo 14/14 con
17 requests / 3 efectos; consumidor privado 18/18 en una ola, 36 requests /
USD 0.90 reservado y 15 offline, sin cambios en la app original. PG 17.4 nuevo:
14 fases y cleanup pasan. Rutina local: nueve fases exit 0, FULL 1.20 con
2.177 pases / cero fallos / 28 exclusiones, 1.999,3 s; total 2.052,50 s.
FULL 1.18: 2.176 pases / un fallo de readiness / 28 exclusiones, 2.013,4 s.
La espera de arranque de una tool no tiene contrato de 100 ms: negativo controlado
con Model de 150 ms falla; la barrera de 1.000 ms ya usada por sus vecinos permite
cancelación observada en 0 ms. Doce ownership + ese control pasan en ambos runtimes;
runtime y assertion de cancelación intactos, sin renombrar la suite roja ni rerun
completo por este cambio del test. TAR de cualificación: 167 archivos exactos,
ocho consumidores limpios / 56 contratos pasan / 46 comandos exit 0. Diagnóstico
estricto permanece rojo sólo por TOML/WebSockex/gproc. El TAR documental final
conserva la fuente runtime cualificada. Recibo: REQ-LLM126 en el relevo vigente;
sin nueva ola cloud, bump/tag/Hex ni cambios globales.

**Rutina local2026-10-02:** el usuario elige validar antes de commit/push en su
máquina y evitar suites automáticas por push/PR. `bin/check` reúne formato,
compile estricto/probes, suite offline, ExDoc y TAR/aislamiento; consumidores
limpios con `--package-consumers`. CI remota queda manual en la rama del PR,
con seis jobs conservados; `main` cambia al integrar.22integration+6postgres
son filtros offline, no timeouts. Ver [verificación](../../development/verification.md).
Rutina comprobada una vez:8fases exit0,2176pases/0fallos/28excl; suite1979.7s
y total2024.1s. Casi todo el tiempo sync; no se demuestra aceleración20×.
Control negativo whitespace exit2 antes de Mix y opciones desconocidas exit64.
Fuente runtime intacta respecto a f69aede; sin re-review ni nuevas llamadas reales.

**Documentación de uso2026-10-02:** encargo explícito de páginas útiles para personas
y agentes. Portada ExDoc, diez guías por tarea, mapa de APIs para agentes y grupos
de navegación por uso/integración/referencia/mantenimiento. El estado actual se
resume sin pendientes obsoletos; su cuerpo anterior queda íntegro en el archivo.
HTML/EPUB conservan ExDoc stock; el formatter Markdown público reubica los enlaces
relativos y protege snippets, con regresión de tooling. `llms.txt` sigue siendo
generado por ExDoc. `bin/check` incorpora `docs-links`; este delta documental se
verifica con sus gates, sin volver a ejecutar FULL ni cualificaciones externas.
ExDoc estricto exit0:116HTML/5135targets,114Markdown(incluido llms)/811targets
y114XHTML EPUB/2837targets, cero enlaces/anchors/recursos locales rotos.
Probe17casos:30bloques ejecutados y11setup parseados, cero warnings. Navegador:
36vistas desktop claro/oscuro y móvil, búsqueda/teclado/sidebar pasan sin errores.
El TAR documental y sus checks de metadata se sellan en el recibo del objetivo;
no se sustituyen los SHA del CI o de las candidatas funcionales anteriores.

**Git/CI030 autorizado2026-10-02:** commit inicial `b709d57` en
`codex/v2-candidate-029`, [PR1 borrador](https://github.com/akorda-software/exagent/pull/1)
y [run37008908156](https://github.com/akorda-software/exagent/actions/runs/37008908156).
Run inicial: paquete/harness pasan; suite1.18 falla por Regex compilada y warnings
de layouts constantes, y suite1.20 se cancela con el siguiente push. Corrección
`dad90ff`: formato canónico1.20, fixtures runtime,178restore+4stream strict en cada
runtime y165testfiles118 compilados sin warnings, sin ejecutar sus bodies.
[Run02](https://github.com/akorda-software/exagent/actions/runs/37010288171) sobre
ese commit: compile ambos/formato1.20/harness/paquete pasan; consumidores remotos
56contratos/0fallos/0excl y comandos exit0, strictdeps rojos TOML/WebSockex/gproc.
Suites118/120 alcanzan timeout3000s con76/72fallos anteriores, sin totales finales:
54rutas temporales no portables y un build env obligatorio por runtime; fanout
espera cinco workers con cuatro slots; JSON-cap depende de latencia ETS; otras
reanudaciones vencen y requieren diagnóstico. No subir deadlines ni contar como
verde una suite cortada. Correcciones causales cerradas: tmp_dir/build real,
barrier por oleadas, oráculo JSON/EFT independiente de IO y menor coste de
normalización/canonicalización conservando bytes/errores/guards. Focales cerrados:
27portables+7fanout+3JSON/EFT por runtime;79casos distintos118/90en120 del frente
de normalización, incluidos55boundaries y ochoSequence corregidos por nombre.
Diferencial1015/1020vectores exacto en ambos;81ACK27.205s→18.968s perfilados.
Una inspección independiente del padre0findings; sin re-review. Correcciones
comiteadas y subidas en `f69aedea1a2f7c94c546fa95b631a71664110b4d`.
[Run03](https://github.com/akorda-software/exagent/actions/runs/37019949320), lanzado
14:27:03UTC, pasa paquete/harness y56contratos consumidores,46comandos exit0;
strictdeps rojos. Ambas suites completas pasan con warnings-as-errors:
2176pases/0fallos/28excl por runtime;1.18 en2706.4s,1.20 en2072.4s. Compile
ambos y formato1.20 exit0; cero compilerwarnings en tests. Las377fuentes de
cada artifact coinciden con el commit. Jobs completos46m20s y35m33s.
TAR SHAeff31a95803c414657333e1344831fcb8b7099460c481a664a3e4b0828fdbd3f:
153archivos exactos al commit. Restricción temporal14:39–14:44UTC impide lecturas;
el usuario restablece acceso14:44UTC y gh confirma ambas suites aún en curso.
Run final **failure** exclusivamente por warnings stock en jobs consumidores:
TOML15(1.18); TOML19/WebSockex19 y gproc9(exporter) en1.20. Sin warnings
ExAgent, supresión, fork ni actualización forzada. Conservar seguimiento upstream
y G5strict abierto; no afirmar CI global verde. Recibos: `ci030/run03/`.
Sin bump/tag/Hex; la pipeline de
publicación será posterior. Recibos privados en `ci030/run02/` y owners disjuntos.

## 1. Dirección y condiciones de cierre

- ExAgent conserva runtime/Model pequeños; **ReqLLM oficial stock será el backend
  principal**, sin fork/vendor/patch/monkeypatch/parser wire privado ni runtime Jido.
- Aprovechar patrones de Jido sin importar su runtime: transiciones explícitas,
  ownership, identidad estable, contexto proyectado y continuación controlada.
- **C7 entra en v2 por confirmación expresa del usuario en esta planificación:**
  aprobación humana persistida y continuación acotada. Sustituye su aplazamiento.
- Las apps actuales son pruebas de concepto y no condicionan el paquete. Se prueban
  consumidores genéricos de APIs públicas, no migraciones de esas aplicaciones.
- Objetivo: **v2.0.0 apta para producción en los perfiles y combinaciones aceptados**,
  con extensiones para otros escenarios. No se certifica cualquier provider,
  despliegue distribuido o efecto externo por pertenecer al catálogo de ReqLLM.
- Tener todas las casillas de implementación no sustituye aceptación externa,
  revisión de candidata y comprobación del artefacto distribuido.

La planificación comenzó con versión nominal1.3.0; la preparación de publicación
2026-10-03 pasa a2.0.0. La versión por sí sola no acredita publicación.
R0–R9 sustituyen H1–H6/H3.0. El plan y alcance anteriores, con evidencia intacta,
están en `docs/archive/2026-09-release-{roadmap,scope}.md`.

## 2. Tablero y dependencias

| Fase | Resultado | Depende de | Estado |
|---|---|---|---|
| R0 | Checkout, baseline y ejecución recuperables | Activación del agente | Verificada2026-09-21 |
| R1 | ReqLLM stock cualificado y transporte duplicado retirado | R0 | Mínimo chat_tools_v1 aceptado offline y G2 real14/14 con GPT-4o-mini vía OpenRouter; otras capacidades siguen según su matriz |
| R2 | Contratos del núcleo y extensiones cerrados | R1 | Aceptada offline2026-09-26; base y R2.3 con review independiente |
| R3 | Runtime, contexto y coordinación operables | R2 | Aceptada offline2026-09-26 tras revalidación independiente R3.4; perfiles externos posteriores de G3/G4/frameworks aceptados según R4/R7/R8 y recibos fechados |
| R4 | Persistencia y primitivas de continuación atómicas | R2; integración R3 | Base offline y G3 real14fases sobre candidata019: restart, ACK perdido, dos resumers, backup/restore y cleanup observados |
| R5 | Aprobación persistida y recuperación de ejecución | R3 + R4 | C7 ordinario/composición/MCP integrado; G3/FlowA8 y Oban SQL prueban pausa/resume y recuperación explícita sin replay en sus perfiles |
| R6 | Composición multi-agente coherente | R3; R4/R5 para pausa durable | Implementado y revisado: secuencia9/delegación10/Flow11. Final00973+11; recetas públicas PASS y A8 SQL entreVMs sobre019. FULL2157sin fallos; guards generales no demostrados siguen cerrados |
| R7 | Observabilidad e integraciones utilizables | R1/R2; cierre sobre R5/R6 | MCP SDK5/5, binding, retrieval/job y LiveView/Oban6/6; Langfuse y Opik A10 nativo/API/UI aceptados con los mismos criterios por mandato2026-10-02 |
| R8 | Cualificación externa, consumidores, carga y CI | R1–R7 pertinentes | G2mínimo/G3/G6 aceptados; ocho grafos56contratos pasan también remotamente. E2E app27aceptados por modelo reutilizando26+08con required header; nullable previo sigue rojo. Cuatro complejos4/4por modelo. CI030 funcional aceptado; strictdeps RED upstream |
| R9 | Revisión final, candidata y release2.0.0 | R0–R8 aceptados | Revisión única cerrada. Versión2.0.0/workflow integrados en main2026-10-04. Deltas envelope/retención159focales con evidencia propia. G5strict rojo upstream aceptado como deuda externa. Clave configurada y lanzamiento autorizado; disponibilidad pendiente de readback real |

```text
R0 → R1 → R2 → R3 ───────→ R6 ──┐
             └→ R4 → R5 ────────┼→ R8 → R9
     R1/R2 ──────────────→ R7 ──┘
```

R4 puede diseñarse tras R2 mientras se cierra R3. R7 y la preparación de entornos
R8 pueden avanzar tras R1/R2; su cierre debe incluir pausa/reanudación y composición.
Orden por defecto para un agente único: R0,R1,R2,R3,R4,R5,R6,R7,R8,R9. Un bloqueo
externo permite pasar a una unidad cuyos prerrequisitos reales sí estén disponibles.
Dependencias de cierre no prohíben preparar interfaces o fixtures antes.

## 3. Método de ejecución y economía de tokens

**Método vigente2026-10-01:** objetivo funcional → implementación/focales →
como máximo una revisión del delta acumulado → correcciones/regresiones → seguir.
Sin re-review ni rerun rutinario del padre; una suite integrada al estabilizar,
no por microsubset. [Política completa](../../development/execution-flow.md). La capacidad de
agotamiento10 recibió review favorable y rerun padre7/7 antes de este cambio;
su P1 interno queda cerrado, sin nuevos tests ni aceptación VM/producto.
Recepción/evidencia única en [R6 implementation](r6-implementation.md).
Los «pendiente de review/padre» de las entradas fechadas inferiores son históricos;
el estado de ejecución vigente está en CURRENT y el tablero§2.

### Cualificación común — 2026-10-02

Fuente funcional: candidata019, nominal1.3.0, TAR SHA256
`4629a1f2d22669b5fc352dcb62b8711cf11a4a2940a0c1fa25f3e98a8611c233`,
152 archivos distribuidos y lock33a222bf…f2bc. Los recibos de cada perfil conservan
fuente, comandos, exits y cleanup. La revisión R9 cubre sólo integración/deltas
nuevos; las unidades ya revisadas conservan su dictamen único.

- **G1:** FULL2157pases/28excluidos, cero fallos funcionales,2276s; exit1 por
  warnings de fixtures y adapters función Req. Corrección causal sólo de tests:
  adapter módulo público con aislamiento Registry y filtro de la app consumidora;
 136focales pasan, exit0 y cero warnings. Se conserva FULLestricto rojo y no se
  repite por estas correcciones. ExDoc real corregido104páginas/2620targets,
  cero enlaces propios rotos; la actualización documental final se sella aparte.
- **G2:** catorce casos reales del perfil mínimo con GPT-4o-mini/OpenRouter,
  ReqLLM1.24 stock,17admisiones/3efectos, concurrency1/retries0. Admisión20requests/
  USD0.50; reserva observadaUSD0.425, factura no observada. No otros providers
  cualificados ni nuevos reruns pagados.
- **G3:** PG17.4 real,14fases, pérdida COMMIT/ACK, dos resumers con un winner,
  FlowA8/crash/restart/freshVM y backup/restore de su DB. SHOWstatement_timeout5s,
 29hijos y PG cerrados. Driver corregido importado; rojos originales conservados.
- **G4:** pareja A10flow/recovery de18+15spans, cinco POST y33ACK. Lectura final
  tres GET/734ms valida33filas/667atributos/12modelos y uso, parentage/estados/
  privacidad. Perfil API v4 documentado desde fuente oficial; ningún POST ni
  productor repetido. API no acredita UI, retención durable ni factura.
  El usuario autorizó inspeccionar su sesión autenticada:12observaciones y248
  atributos coinciden en la UI, cinco capturas inspeccionadas. Pausa/resume
  mantienen run_id/record_id con nuevo attempt_id; retries, calidad/procedencia,
  costes estimados en cents y contenido ausente observados. Recibo UI
  a2058c08…d8f3, sin nuevos Producer/Collector/Model ni consultas REST directas.
  Tokens sintéticos y estimaciones no son factura; la UI no prueba retención.
- **G5:** ocho grafos×siete contratos=56PASS, sin skips/exclusiones; SDK5/5 y
  LiveView/Oban6/6 más crash73/recover0 sobre el mismo TAR. Los ocho diagnósticos
  estrictos salen1 por TOML/WebSockex/gproc oficiales, sin warning ExAgent.
  TOML0.7.0/WebSockex0.5.1 son las últimas releases; gproc1.3.0 corrige sus sitios
  pero grpcbox0.18.0 exige~>1.2.0. Sin suppress/forks/updates arbitrarios.
- **G6:**18filas×200muestras, dos soaks200/c8 y saturación64runs/capacity32/
  batch_ceiling8; límites y cleanup medidos con TestModel. No SLO del backend,
  soak prolongado ni garantía hardRAMpredecode.

Los cambios posteriores a019 incluyen documentación, soporte de pruebas y dos
fixes causales de la receta opcional aislada (proyección pública e IO binario).
La nueva
identidad declara ese delta y conserva la cualificación funcional de019.
Los recibos/hashes completos están en
`docs/orchestration/2026-10-01-v2-codex/FINAL-CANDIDATE.md` (sólo checkout).
Langfuse G4 visual queda aceptado en ese perfil. El mandato posterior del usuario
exige la misma profundidad en Opik: nativo/API33/33,667attrs/12usage aceptados
en candidata025 y workspace de pruebas autorizado `tehsuso/exagent`; UI12casos/
248attrs y siete vistas reales inspeccionadas aceptados, recibo e0a9be73…3e0f9.
Navegación/captura inestables conservadas como limitación. Se conservan fallos500ms/1s y el perfil finalHTTP3s,
RPC3.5s/VM5s/export20s/owner28s/Collector30s sin retries ni ampliar el guard30s.
Detalle en el registro del checkout `OPIK-ACCEPTANCE.md`. Sin
repetir las ondas Langfuse ni el proveedor pagado. CI remoto exacto sigue pendiente; sin bump,
commit/publicación ni modificación de aplicaciones consumidoras.

**P1 exhaustion composicional —2026-09-29, revisión pendiente.** Record calcula
el máximo de copias terminales más reservas remanentes sobre cualquier subconjunto
de nodos agotados, con crédito exclusivo de sus slots retirados. Fuente−1/exact/+1
del probe muestra rechazo temprano/cierre/cierre. Original sin editar conserva rojo
en control roomy sink-funded; copia con ajuste autorizado de dos líneas pasa2/2,
sin relajar±1 ni cambiar producción. Matriz permanente10 nuevos/171.3s,69existentes
seleccionados/323.0s y10oracle/legacy/10.6s (246excluidos), todos exit0; compile118WA,
formato global/diff0. Conservation por fase/slots propios/preimágenes/escaping y
negativos de source/raw; sin aceptación Frame10/VM/R6. Review original y probespadre
pendientes; detalles y rojos de fixtures preservados en R6 implementation.

**Output exhaustion CAS10 —2026-09-29, revisión pendiente.** Implementación interna
de la decisión autorizada: última atestación retry terminal sin permiso IO ni used++;
entry/history/nodefailed/raw delegado/frontier atómicos y certificado de fuente,
descriptor, counters e historia exactos. Mixed CALL/NODE orden estructural, drain/
failed/refund existentes y capacidad de copias/recibos conservados. Pruebas CAS0/1/N,
mutaciones, dos órdenes estructurales y de llegada, ambigüedad, pause/reclaim y
source±1 en [R6 implementation](r6-implementation.md). No productor10/VM/R6 aceptados;
raw/host/root fatal generales, retención fatal y recovery permanecen cerrados.

Gates finales:164 seleccionados (incl9 nuevos)/438.9s y166 legacy/209.8s, todos exit0;
compile117WA, formato global/diff0 y8 hashes runtime/tests estables. No FULL; los
focales anteriores se solapan. Capacidad mixed1213099 y step-only234759, fuente±1;
límites callfatal previamente revisados siguen pasando. Detalle exacto en R6.

**Fix P1 control final/recibos CAS10 —2026-09-29, review pendiente.** Runtime sólo
Record:4116 bytes del allowance existente por call separados de alternativas
success/cancel, crédito de crecimiento JSON final exacto sin tocar raw/frontier;
recibo settled child/host y resolution gastados sin duplicar crédito effect/consumed.
Repro original rojo1/2→verde2/2; variante child detectó recibo pendiente, corregido;
regresión exitosa de consumo también conserva su recibo. Nuevas pruebas CAS con
sourceMAX antesfatal±1, roomy, raw/final4096, receipts512 escapados, Unicode/plain,
siblings completed/cancelled y crédito4092 exacto. Gates finales134seleccionados
(incl6nuevos)/384.2s, original2/2, legacy4/4; compile116WA/formato/diff0. Identidad en
[R6 implementation](r6-implementation.md). No aceptación fatal/productor10/VM/R6;
legacy y guards restantes intactos, review independiente y probes padre pendientes.

**Call-fatal failed closure CAS10 —2026-09-29, revisión acumulada pendiente.**
Implementado finish interno10 sobre fatal de call final confirmado: drain de trabajo
ya admitido, blocked conservando evidencia, cancelled sólo no terminal elegible,
failed raíz/refund del claim único, get/status/delete y reset estructural cerrado.
Ambigüedad impide cierre; no consumption/ToolReturn ficticio ni doble accounting.
Reserva alternativa de cierre antes de admisión, recibos/frontier separados. No
productor10/publicresume/VM/PID-drain/R6 aceptados. Raw/host/root/node fatal,
exhaustion/output_failed/retention-fatal/recovery/general cancel/expire pendientes
y cerrados. Evidencia exacta, fallos históricos y matriz en R6 implementation.
Owner final150/150 (incluye8 nuevos), legacy4, compile115WA/formato global/diff0;
tests trusted CAS, no aceptación independiente ni garantía worker/VM.

**Fatal-control CAS10 parcial —2026-09-29, revisión pendiente.** Confirmación final
de wrapper y cierre de nuevas admisiones atómicos; selección por ruta/orden original,
drain de outcomes/wrappers ya admitidos, reserva adicional de copia frontier. No es
cierre de la misión fatal10: raw/host/root/node, output_failed/exhaustion, resolución
fatal, blocked/cancel estructural, failed terminal/refund/fachada y su matriz de
capacidad siguen pendientes/fail-closed. Productor9/legacy intactos; sin claim VM/R6.
Evidencia, históricos rojos y límites en [R6 implementation](r6-implementation.md).
Gate histórico114/115 conservado: límite fijo del oráculo rechazaba antes de dispatch.
Tras autorización puntual del principal se deriva el umbral del flujo CAS/reservas
actuales, manteniendo raw65536±1 y añadiendo el límite original como rechazo preciso
antes de dispatch. Rerun completo116/116 exit0, focal18/18 y legacy4; runtime intacto.
No se acepta por ello fatal10 completo/producto/R6; revisión acumulada pendiente.

**Cierre exitoso CAS10 —2026-09-29, revisión independiente pendiente.** Implementado
step_output atómico/plain+typed, avance de prefijo y terminal raíz con certificado
global y refund único del claim vigente. Flujo Aeffect→B(Dtypedretry/Epause2)→C
conserva contexto/evidencia/accounting; bytes pendientes plain se reservan antesACK,
sin tocar la reserva typed aceptada. Record/get data-only; CompositionRestore10
permanece cerrado, pendiente consumer seam terminal con definition binding. No
productor10, VM, callbacks/quiescencia viva ni R6 aceptados. Fatal/recovery/cancel/
expire/uncertain siguen rechazados. Evidencia exacta y límites en
[R6 implementation](r6-implementation.md).

**Fix causal output-capacity10 —2026-09-29, revisión pendiente.** La review bloqueante
reprodujo2 fallos del mismo defecto: ACK sin reservar copias de consumo obligatorio.
Record incorpora reserva pendiente history/result y proyecciones correlacionadas,
crédito materializado sin duplicación y recibo consumible. Originales v4:3/5 antes,
5/5 después sin cambiar oráculos;7 casos permanentes de boundary±1/escapes/recibos
máximos/replay/siblings/históricos y rechazo temprano preciso con control positivo.
Detalle y gates finales en [R6 implementation](r6-implementation.md). No aceptación
de output10, productor/VM ni R6; negativos y productores legacy intactos.

**Output tipado/retry CAS10 interno2026-09-29 — revisión pendiente.** Integradas
atestación, consumo sin request nueva, pause2decide/reclaim y terminalchild tipado
con raw canónico y wrapper independiente, preservando accounting. Certificado global
de hash/source/fingerprint/posición/historia/contadores y límites; callbacks no se
reejecutan al decode. Regresión seleccionada380 pasa (no FULL); gates finales y
casos nuevos detallados en [R6 implementation](r6-implementation.md). Sin cambios
de tests antiguos ni productores9. Exhaustion/fatal no certificado, rootterminal,
recovery/uncertain/cancel/expire y productor10/VM siguen fuera; no aceptación R6.

**Accounting CAS10 interno2026-09-29 — implementado, revisión pendiente.**26 tests
nuevos verifican contribuciones cualificadas Model/tool, Scope2 ancestral root/B/D,
partial/normalized/costes, pause2decide/reclaim y continuación hasta D→wrapperY→B,
sin doble contribución ni repricing. Seam ScopeLedger nil autorizado y corregido con
decoder existente; Usage.sum/Retention intactos. Reservas host y cuotas se comprueban
en admisión; observación/ledger/outcome y consumos correlacionados atómicos. Regresión
seleccionada235 y2 probes separados pasan tras permiso puntual para cambiar sólo el
oráculo Model no nulo por commit+operación/counters exactos/cero observado≠nil. Rechazo
wrapper intacto; compile112WA/formato global/diff verdes. Históricos234/235 y232/233
preservados. Revisión independiente pendiente, sin aceptaciónFrame10/R6.
Detalles y artefactos en [R6 implementation](r6-implementation.md). Productor10/VM,
outputretry/rootterminal/uncertain/fatal/cancel/expire continúan fuera del subset.

**Corrección causal CAS10, revisión independiente pendiente:** los cuatro defectos
de la review bloqueante tienen regresiones rojo→verde: historial omitted no autoriza
Model nuevo, child unknown rechaza sin perder wrapping, reserva descontada sólo por
resultados JSON materializados y motivos host post-hook atestados sin recalcular args
originales. Tests permanentes con create/CAS/roundtrip, cierre bounded y límites±1;
detalle de comandos/errores de oráculo en R6 implementation. No aceptación subset
ni expansión: productor9 intacto,10/usage externo no nil/output retry/rootterminal/
uncertain/fatal siguen cerrados; nil no significa coste cero.

**Checkpoint interno2026-09-29 — Store/CAS10 parcial, pendiente review.**
Create→claim→B/delegadoD con sibling settled+2asks→suspend/pause→decisiones públicas
parciales→ready/reclaim/frontier probado con roundtrip en cada ACK; childrawX→wrap→
finalY→reduce/consume también. RequestData2 preimagen exacta bajo contexto interno10;
legacy1/productor9 intactos.113 focales (14 nuevos),207 legacy seleccionados.
Source/effect/observación/outcomes atómicos; fallos attach/raw/settle/pause, lost ACK,
dos claimants, epoch/fence, input no-default, hash/schema/refs y capacidad cubiertos.
No quiescencia de workers/VM ni productor10. **Pendientes del mismo frente:** uso
externo no nulo, output resolutions/retry, terminal raíz/recovery; fatal/output_failed
siguen cerrados. Sólo ausencia de uso admitida aquí, nunca promesa de coste cero.
No marcar R6 ni transiciones10 completas; integrar pendientes antes del productor.
Evidencia/limitaciones en [implementación R6](r6-implementation.md).

**Incremento interno2026-09-29 — fuentes child/host, NO admisión10.**
Conversión childterminal pura: success exacto, failed con proyección portable lossy
aprobada; omitted/cancelled no inventan payload. Certificado SOURCE enlaza padre,
request/call/binding y fuente única, bytes/control exactos y sin effect/accounting
ficticio. No confunde raw con output final transformado por hooks. Host enum parcial
cerrado: permission_denied observado, sin evaluar autoridad actual. Otros caminos
predispatch necesitan representación de preparación fallida (unknown tool no tiene
schema/binding válido); no se inventan. Entryglobal/Record/transitions/productor10
cerrados; wrapperfinal, cancelación con raw previo, authority/requestdata y
globalfatal/outputfailed pendientes. Fixtures coherentes sintéticas, no productor/VM.
Evidencia de comandos y limitaciones en `/tmp/opencode/frame10-sources-JCYces/REPORT.md`.

**Incremento interno2026-09-29 —partición raw e historia10, certificado aún incompleto.**
Los mismos lectores comprueban globalmente efectos tool, operaciones contributed y
outcomes actuales; fases sin fuente/running externo/raw/wrapping/blocked sin fabricar
resultados. Replay desde el primer batch con consumo exacto comprueba los contadores
de entrada al reducer y rechaza borrar batches históricos con sus efectos.14 casos
adicionales: focal79 (35 gramática +44 journal/output), legacy selectiva62, ambos exit0.
Un rojo intermedio detectó estados de effect inventados `intent/uncertain`: corregidos
a `running`, conforme Record/Retry; ambos inventados ahora son negativos explícitos.
No FULL/VM ni aceptación global10. Hay ambigüedad pendiente de decisión para preservar
la conversión de delegado fallido: razones distintas producen el mismo error portable
actual pero distintos raw ToolReturn; no se eligió silenciosamente otra proyección.
Prueba y detalles en `/tmp/opencode/frame10-journal-complete-FXHNF6xU/REPORT.md`.
Child/host, request-data/authority y fatal/output-failed siguen pendientes; gates
evidence10/Record10/transiciones10 cerrados. La misión de certificado completo NO cerrada.

**Incremento interno2026-09-29 —journal10 parcial, gates cerrados.** Helpers existentes
`ToolEvidence.calls/reduce_resolution` verifican Record original, Models y batches admitidos,
hash/orden/call binding, final effect-backed raw/final y accounting none/contributed,
reducción retry/reset/fatal y consumo adyacente índice/hash. OutputResolution10 añade
posición suspended-response y retry consumido sin request sucesora ficticia, con árbol,
historia/modelos/counters reales; failed genérico continúa rechazado.30 casos nuevos
sintéticos, focal65/65 incluyendo35 de gramática; regresión legacy279/279 (527.4s),
compile forzado110WA/formato global/diff sin errores; no productor10/VM10/atomicidadCAS.
`evidence?10`, Record.execution10 y transiciones10 siguen cerrados. Pendientes: child
conversion pura, host reasons, raw parcial, tool-orphans/evidencia global y cadena de
retries, failed/output fatal exacto, integración runtime. Informe y gates restantes:
`/tmp/opencode/frame10-journal-fresh-iVQZzt8g/REPORT.md`. No aceptación Frame10/R6.

**Incremento interno2026-09-29 —Frame10 todavía inactivo.** Gramática tipada de
árbol/nodos/links/frontier y Call10 raw/control implementada con pruebas sintéticas;
Record y transiciones rechazan10, productores continúan9. No es aceptación de
delegación ni certificado de evidencia/quiescencia. Focal final35/35 y regresión
349/349 (incluye33 casos nuevos anteriores), compile109WA/formato global/diff0;
sin FULL ni review nueva. Pendientes: fuentes host,
atestaciones journal/model-order/hashes/accounting, OutputResolution10, reducer/
consumo, transiciones/resolver/drain y vertical VM. Alcance y reemplazos prevalentes:
`docs/orchestration/2026-09-28-native-f19085/tasks/structural-delegation.md` (última
sección). La recepción de producto vigente sigue siendo la siguiente.

**Recepción vigente2026-09-29 —evidencia activa Frame9 aceptada offline acotada.**
Misma Composition.resume/3 con recover explícito/referencia exacta: final/resuelto/
accounting aceptado/control completo, prefijos tools propios y output retry/success
actual atestado, incluidas approvals históricamente consumidas. No autorización de
request nueva por coincidencia de ID/args; current allow no supera original ask.
Record/retry plans globales antes de vista privada, reducers con Record original,
contadores host exactos sin repricing/redebit y uso cualificado conservado.
Owner FULL1845/28/1410.3s exit0, compile109WA/formato global/diff0,55casos=25+30;
review favorable40existentes+4propios, identidad9+306. Padre9hashes/copia roundtrip,
mismos4probes corregidos4pases/16.7s/exit0, no adicionales. Informes/SHA/log en
[implementación R6](r6-implementation.md). Owner54/55 rojo→4focales→FULL verde y
harness fallidos conservados; review original3/4 por oráculo allow sobre ask no se
reinterpreta verde: copia corregida4/4 sin source fix. Fatal actual falla sin C/refund
final, fatal histórico negativo; preparación typed host prioritaria. Retry estructural
unsupported, tool exception intent unresolved sin unknown confirmado. Parse inflado
no equivale a CAS válido oversized; capacidades separadas. Legacy7/8/single9/C7
allpending intactos; ETS/VM ficheros no certifican SQL ni preempción de callbacks.
No mixed/raw/uncertain/delegación/router/paralelo/general R6/SQL/live/producción.
Siguiente: investigación estructural sólo lectura delegación+C7 quiescente/mixed-control,
sin implementación activada ni sustituir obligaciones de producto por microsubsets.

**Histórico de la misma unidad, ampliación de matriz2026-09-29 —antes de aceptación.**30 casos
adicionales (55 acumulados), runtime intacto: authority/binding/effectiveargs sobre
approvals consumidas, contribuciones tool cualificadas, observability con deadlines,
owner kill/fencing y capacidad activa±1 separada del parser. Evidencia recuperable en
`/tmp/opencode/sequence-active-matrix-xzij2ykz/REPORT.md` y R6 implementation. FULL
integrado único1845pases/28excluidos/1410.3s exit0, compile109WA/formato/diff0 y306/306
identidades fuente intactas. Review independiente y aceptación padre pendientes.

**Histórico: checkpoint funcional autorizado2026-09-29 —antes de aceptación.**
Mandato sellado `sequence-active-evidence.md` posterior a la recepción8.41. Runtime
delta sólo CompositionRestore: vista privada por hoja tras validación global,
batch/prefix final resuelto, output retry/success actual y approvals consumidas exactas.
25 casos nuevos incluyen A→B dos approvals públicas→batch resuelto→VMfresh→output
retry→segunda VMfresh→B→C;6requests/3tools/coste58, historia inmutable. Dos negativos
antiguos exactos autorizados ahora verifican éxito. Checkpoint y matriz pendiente
en [R6 implementation](r6-implementation.md); FULL final/review aún no ejecutados.
No cierre por helper ni aceptación R6; continuar la misma unidad funcional.

**Base recibida2026-09-29 —C7 secuencia todo-pending aceptado offline antes de evidencia activa.**
Pausa raíz ACK y hoja proyectada, halt antes de C, dos decisiones host (partial
pending/último approve ready/deny terminal), nuevo claim y resume VM sin replay del
prefijo; counters/budget/refund exactos. Owner FULL1790/28/1121.2s exit0 separado de
review favorable271existentes+7propios/compile108WA/formato global/diff0, identidad
15+303; padre15hashes/helper/runner y roundtrip de copia, mismos7probes7pases/13.2s
exit0. Informes/SHA y log en [implementación R6](r6-implementation.md).
57casos owner=43+14, sin sumar reruns. Padre recibe los dos antiguos negativos
causales sin inventar autorización previa; históricos y provenance conservados.
Allpending se certifica post-resultados async: mixed puede tener efectos y falla
cerrado sin pause/refund, no barrera atómica preadmisión. Currentdeny puede dejar
outcomes denied y continuar C sin tools B, distinto de admindeny terminal.
Refs/policy preclaim no equivalen a schema/Model efectivo postclaim. Record2/Frame9
experimental direccional; lectores viejos rechazan nuevas filas, deadlines antiguos
intactos. No mixed/raw/delegación/general R6/router/paralelo/SQL/live/producción ni
binding MCP endpoint/principal o preempción de callbacks iniciados. Siguiente unidad:
investigación sólo lectura, sin nueva implementación activada.

**Histórico C7 secuencia, implementación autorizada2026-09-29 —antes de aceptación.**

Ampliación de matriz owner fresco:14 casos adicionales, focal129/129 exit0.
Token parse±1 separado de capacidad CAS, cambios postapproval refs/policy/schema/
binding Model real, observability batch aprobado y siguiente Model con expiración
budget/lease y positivos. Runtime intacto; artefactos en
`/tmp/opencode/sequence-approvals-matrix-f14f3b0f/REPORT.md`. FULL integrado único
1790pases/28excluidos,1121.2s,exit0; compile108WA/formato/diff0. Identidad acumulada
15rutas y provenance de dos antiguos negativos en R6 implementation;
review/aceptación abiertas.
Mandato sellado `sequence-approvals.md` sustituye el estado de investigación del
hito inferior. Vertical funcional Acompleted→B dos ask→pausaACK→decisiones públicas→
ready→VM nueva B→C implementado dentro de seis módulos, Record2/Frame9/Approval1.
Pausa raíz exacta/refund, decisiones inmutables, restore por evidencia, historial
aprobado y límites temporales/capacidad cubiertos por nueva matriz. Evidencia actual
y pendientes en R6 implementation y `/tmp/opencode/sequence-approvals-f153afda/REPORT.md`.
Owner43casos nuevos, focal final105/105 y FULL final único1776pases/28excluidos,
1098.2s exit0; compile forzado108WA/formato global/diff0 e identidad303/303 intacta.
Review independiente, aceptación C7/R6 y gates externos siguen pendientes.

**Base recibida2026-09-29 —recuperación acotada aceptada offline, anterior a C7.**
Composition.resume continúa ready9 empty/between/input sin operaciones propias y
terminal texto sin tool-history propia/typed-succeeded admitido; completed data-only,
recover explícito y prefijo sin replay/repricing. Helper cerrado exacto, claim ACK,
deadline cached y guard post-intent-ACK preservan autoridad, counters y partial.
Owner FULL1733/28/967.8s exit0; review fresca favorable29(2+10+17)+113+3observability;
padre identidad6/6 y mismos15(2+10+3) probes,12.6s exit0 en copia completa nueva con
roundtrip de rutas. No15casos adicionales. Informes/SHA y log padre en
[implementación R6](r6-implementation.md). Sustituye pendientes de recovery inferiores;
rojos P1/P2, harness y sampling10ms permanecen históricos. Finito abandonado agota;
ilimitado positivo bajo límites vigentes; antiguos deadlines persistidos no se amplían.
No preempción atómica de callbacks iniciados, batch/output-retry activo multileaf,
raw/uncertain, C7 composiciones, delegación/router/paralelo, R6 general o SQL/live/producción.
MCP SDK y R7/A9/G4 conservan su alcance separado. Próximo C7 es investigación sólo
lectura, no mandato de implementación; sin bump/publicación.

**Histórico P1 residual ACK intent —2026-09-29, antes de review.** El review posterior
reprodujo Model IO después de budget/lease expirados al retener el ACK del intent.
El motor compartido revalida Scope justo antes de dispatch buffered/stream y calcula
timeout restante sin renovar deadline. Intent confirmado queda unresolved si no hay
IO. Recuperación del worker interrumpido preservó código/tests y rojos originales;
17regresiones dispatch pasan, incluidos siblings tool negativos/positivos;113focales
y10probes originales intactos pasan. Los dos probes causales nuevos también pasan.
Gates finales e identidad en R6 implementation y
`/tmp/opencode/sequence-intent-fix-recovery-unique/REPORT.md`. FULL final1733pases/
28excluidos/967.8s exit0; compile107WA/formato global/diff0,420/420rutas pre-FULL
intactas tras el gate. Notas de cierre posteriores. No aceptación recovery.

**Histórico recovery corrección de review P1/P2 —2026-09-28, antes de nueva review.**
Tres rojos originales reproducidos en copias nuevas; dos causas: reserva renovada
tras on_writer y valores root inválidos admitidos antes del claim. Deadline único
desde ACK, checks de preparación y validación Scope pre-CAS implementados; probes
intactos10/10 verdes. Regresiones permanentes owner/codec/preflight/sucesor/ACK y
opciones root añadidas; rechazo estructural de estimador aridad1 también pre-CAS,
sin ejecutarlo ni cambiar scopes ordinarios. Focal amplio446pases previo a ese
último ajuste; focal final74pases y probes finales10/10 más causal3/3 (mismos fallos
originales), todos exit0. Gates finales en R6 implementation y
`/tmp/opencode/sequence-recovery-fix-f159fe36/REPORT.md`; FULL1706 inferior es
histórico previo al fix. Recovery permanece sin aceptación; status lo mantiene el padre.
**Cierre worker2026-09-29:** FULL único final1716pases/28excluidos/948.9s exit0;
compile forzado107WA/formato/diff exit0. Identidad runtime/tests296/296 intacta
tras FULL; docs de recepción posteriores identificados aparte. Review independiente
y probes padre siguen requeridos antes de aceptar recovery.

**Histórico recuperación de secuencia implementada2026-09-28, antes de revisión independiente.**
API experimental resume con referencia estricta, recover explícito, prefijo cerrado
sin efectos históricos y mismo Writer/Scope/ledger. Checkpoint1 focal56pases/33.6s;
checkpoint2 integrado410pases/659.7s incluye VM real betweenA/inputB/terminalB,
texto/typed-succeeded, prefijos tools/retries, CAS/ACK/budget/autoridad/cleanup y
matriz pública ±1. Tras corrección temporal CAS/ACK, focal33/51.0s y **FULL final
1706pases/28excluidos/933.0s exit0**, compile forzado107WA/formato8fuentes exit0.
Gates finales y alcance exacto en R6 implementation y
`/tmp/opencode/sequence-recovery-f15f35af/REPORT.md`. No autoaceptación de recovery,
R6 general ni producción; aceptación anterior de run permanece separada.

**Base recibida2026-09-28 —secuencia durable aceptada offline, anterior a resume.**
`Composition.run/3` ejecuta N pasos con único Scope/Writer/claim/presupuesto,
mapping confirmado y refund raíz final; completed multileaf es inspección data-only.
Review favorable62focales+5probes previos en copia corregida+2nuevos terminales;
padre26/26hashes y cambio único exacto de assertion, mismos7probes7pases/3.3s/exit0.
Owner FULL1673pases/28excluidos/885.2s exit0 es evidencia separada, no otro FULL.
Informes/hashes/log padre en [implementación R6](r6-implementation.md).
Original4/5 y FULL1651/1652 conservan sus fallos históricos. Se sustituyen sólo los
pendientes de esta unidad; no restore activo multileaf/C7 composiciones/rawuncertain/
delegación/router/paralelo, R6 general ni SQL/live/producción.

**MCP SDK —aceptado offline acotado2026-09-28.** SDK oficial Python `mcp2.2.0`,
stdio `2024-11-05` y HTTP `2025-06-18` JSON/SSE × session/stateless, tools textuales
localhost mediante Client/Tool/permisos reales: discovery/schema/call/error/DELETE/
cleanup. Owner5/5 y review5/5 sin skips son los mismos cinco casos, no diez distintos
ni un rerun padre. Owner `/tmp/opencode/mcp-sdk-interop-G1ERXY8j/REPORT.md`, SHA256
`727d2a29e8060160b003b596ab7e3e64970434d72396c11583cb917df96a90e9`;
review `/tmp/opencode/mcp-sdk-interop-G1ERXY8j/review-fresh/REPORT.md`, SHA256
`e52735d55e26768b441a02c3469fa0d455401356613d5c424baac9ac849660f1`.
Review comprobó procedencia/SDK sin parches,128archivos wheel/28deps,24respuestas
HTTP, efectos/permisos/lifecycle y cleanup6PID/4listeners; padre cotejó cinco módulos
MCP ROOT/copia byte-idénticos. Límites65KiB/pending4/tools4 sólo HTTP; stdio defaults
8MiB/128, sin estrés. Harness portable pendiente de integración ROOT; repetir en
directorio nuevo porque runner escribe endpoints.json, nunca sobre entrega sellada.
No OAuth/TLS/cancel/reconnect/chaos/C7binding/protocolo2026/otrosSDK/multileaf/SQL
ni cierre R7.4/A9/R7/G4. Esta recepción es sólo documental.

**Frame9 corrección de dos P2 —2026-09-28, aceptada offline.** Descriptor separa
admisión de mapping y conserva razones; Composition maneja pérdida Writer en
apertura/lecturas usando sólo ACKs recibidos, subtotal partial y sin token inventado.
9casos permanentes nuevos más assertions causales; focal62 pasa y matriz12 real
pasó en la ejecución amplia previa (un fallo de barrera nueva, luego corregida).
Los5probes originales intactos pasan de3/5 a4/5: el rojo residual exige la vieja
razón invalidinput, incompatible con preservar la cuota exacta requerida. No se
modifican sus assertions ni se presenta como gate verde. Gates integrados e identidad
en `/tmp/opencode/sequence-fix-unique/REPORT.md`; revisión y probes padre recibidos.
FULL integrado1673pases/28excluidos,885.2s suite/886.3s comando, exit0;
compile-forzado107 WA, formato y diff exit0. Offline WA48seed37556; aceptación acotada arriba.

**Frame9 cierre de matriz —2026-09-28, incluido en aceptación acotada.** Nueva matriz12casos
usa Composition.run/Writer/Store reales: límite público±1, JSON+cleanup±1,
token±1 y horizonte receipts con checkpoints CAS auténticos en outputA/inputB/
intentB. Ajuste causal autorizado: assert export de run/3; resume/2 y demás
negativas intactas. Runtime sin cambios. Gates finales y manifiestos se registran
en `/tmp/opencode/sequence-frame9-boundaries-f1651f1d/REPORT.md` y R6 implementation;
owner focal112/166.5s, compile-forzado107 WA y FULL1664pases/28excluidos/880.9s,
exit0 offline WA48seed37556. El FULL1651/1652 fallido sigue como evidencia histórica;
review posterior aceptó la secuencia en el alcance anterior, no R6 general.

**Histórico Frame9 fase2 — API/proyección integrada2026-09-28, aún sin aceptación en ese hito.**
`Composition.run` usa el loop/Writer/Scope existente; proyección confirmed común
con completed data-only, metadata/token previo a cleanup y tracing OTel existente.
Oráculos API, VM, owner kills/tickets/accounting y fixture auténtica8 incorporados;
en ese hito quedaban matriz exacta±1 y review fresca. Gates/pendientes y
artefactos en `/tmp/opencode/sequence-frame9-phase2-f168b0f9/REPORT.md`.
Owner compile107/formato/diff0 y576focales; FULL1651/1652,28excluidos,exit2:
expectativa histórica de ausencia de `Composition.run/3` en
`composition_definition_test.exs:40`, fuera de allowlist, no editada. Requiere
autorización causal para actualizarla y revalidar, recibida en el cierre de matriz
arriba; el FULL fallido se conserva, sin excepción al gate.

**Histórico Frame9 fase1 — vertical A→B→C integrada2026-09-28, aún sin aceptación en ese hito.**
Un único Writer/Scope/CAS persiste texto/tools/typed/retries, mapping confirmado,
tickets PID/revisión/índice y presupuesto intacto entre pasos con refund raíz final.
Productor/Record/Transition9 integrados; lifetimes7/8 conservados; restore activo
multi bloqueado por binding, completed data-only. Gates nuevos y pendientes exactos
en `/tmp/opencode/sequence-frame9-f16bf3ff/REPORT.md` e implementación R6. Fase2
Composition.run/proyección/tracing integrados en fase2 arriba. Revisión fresca requerida.

**Histórico Frame9 fase1 — hito preparatorio parcial2026-09-28.**
Validación estructural explícita de prefijos y partición de evidencia leaf/global
implementadas.31pruebas nuevas; focal523pases/537.6s WA48seed37556,exit0.
Productor8/Record/Writer/Transition intactos: todavía no hay ejecución A→B→C,
tickets multistep, refund final ni restore9. No cierre de fase1 ni R6.
Continuar el mandato `tasks/sequence-frame9.md` del run nativo vigente conservando
este delta probado. Informe recuperable
`/tmp/opencode/sequence-frame9-f16d8c61/REPORT.md`; matriz y límites en
[implementación R6](r6-implementation.md). No FULL en este hito preparatorio.

**R6 Frame8 final/control —aceptado offline acotado2026-09-28:** subset autorizado en
`tasks/next-r6-frame8.md` del run nativo vigente. Baseline402archivos preservado en
`/tmp/opencode/r6-tools-f17600f0/REPORT.md`; primer informe parcial preservado aparte.
Review fresca50casos distintos (43focales+3independientes+4adyacentes), sin P1/P2
reproducible: `/tmp/opencode/r6-tools-review-fresh-928a/REPORT.md`, SHA
`326c054b6cbd08c7d42db6df699dcad2354f7058519724b1a761ca5e93ae2439`.
Padre cotejó source12/12 y reejecutó3probes intactos WA48seed37556 exit0/9.3s,
`parent-probes.log/.exit` y JSON nuevos timestamped en ese directorio. Acepta sólo
single-leaf Frame8 final/control/prefix; no raw/uncertain/no-control/rejected/omitted,
legacy7tools/approval-retryplans/delegación/A→B ni R6 general/SQL/cloud/live.
Evidencia owner separada, REPORT SHA
`74024782c03dd74401d9d9f371ee41f8b185a5e2d9d813c193ec2726d2a9c71a`:
compile107/focal261 (99nuevos), MCP37 y FULL siguiente. Esta recepción docs5 es
posterior a los bytes revisados; siguiente unidad requiere propuesta contrastada.
**Entrega final owner recibida:** oracle MCP autorizado admite
DOWN normal/killed con PID/ref exactos; dos regresiones fuerzan ambos órdenes sin
cambiar plazos250/2000, preservando cierre/timeout/pending/late-success y cleanup.
Focal MCP+probe original37pases/1.9s, formato/diff exit0. FULL final1568pases,
28excluidos,716.8s,WA48seed37556 offline,exit0. Manifiesto405archivos
SHAfb4bb3b5cff4ae7691c269655073db61770ab940cfb4ec4fa9c88e08bc0d53b3.
Runtime R6/MCP estable; siguientes entregas fallidas se conservan como historia.
ROOT/build liberados en REPORT; aceptación de la unidad recibida arriba, no R6 completo.
Los pendientes de autorización/review siguientes pertenecen a entregas históricas.

**Entrega anterior owner:** padre autorizó el test output_retry_restore1374; se
actualizó sólo ese caso a success data-only con historia/accounting/no_new_io y
codec host una vez, conservando vecinos. Focal4/4,6.3s,formato/diff exit0. Nueva
identidad405archivos SHA94c1c8a3710146fbf099a127fae468cf4b583869755bff177d5e953b9bc59795;
FULL1565/1566,28excluidos,719.8s,WA48seed37556 exit2 por fallo DISTINTO:
MCP streamable_http_test643 espera DOWN:killed, recibió normal y cierre de socket.
MCP intacto. Diagnóstico externo local2/2 fuerza ambos órdenes transporte/guardian,
verifica socket cerrado/timeout/rechazo late-success; original aislado2pases. No
FULL verde por restar el caso; decisión del padre fuera allowlist y review pendientes.
Lo siguiente conserva la entrega anterior y su fallo ya corregido bajo autorización.
Implementado consumidor current-first, prefijos continuables y batch final/resuelto,
sin replay ni doble accounting. Matriz nueva99casos, focal final261pases/266.1s,
compile forzado107/formato/diff exit0. FULL integrado nuevo1565/1566pases,
28excluidos,717.3s,WA48seed37556,exit2: único fallo es el negativo obsoleto indicado
abajo; no gate aceptado ni review fresca todavía. Rojo causal2→verde2 y fallos de
fixtures conservados. Padre autorizó actualizar sólo el negativo productor780/801,
ahora positivo. Focal anterior217/218 detectó otro negativo obsoleto fuera de allowlist:
`composition_output_retry_restore_test.exs:1374/1381`, prefijo final→output success.
Permanece intacto y pendiente de autorización; no aceptación ni cierre R6.
Manifiesto previo al FULL405archivos SHA170a594e101565e186926a39d95dd2a2315c7d52ea4f507c4c1b1b525ea5fee1,
sin cambios producto/tests tras gates. Recepción documental final separada en REPORT.

**Integración MCP HTTP —2026-09-28, aceptada offline tras review integrada del padre.**
Padre revisó diff/docs, cotejó377/377archivos del manifiesto y nueve rutas
byte-idénticas a la entrega privada. REPORT owner
`/tmp/opencode/exagent-integration-mcp-qlq7ladh/REPORT.md`, SHA
`9b192949fa5a68988909f8766d278052d4bfcb7351679b3f8efeb996f9f3a208`.
Review padre ROOT:77pases (8probes intactos+69adyacentes),20.9s, WA48seed37556
exit0; `parent-review.{command,log,exit}` en ese directorio. Estos77 casos son
evidencia del padre, separados del FULL1467/28/508.9s owner siguiente; no nuevo FULL.
La recepción documental posterior actualiza cuatro docs, incluido el documento MCP;
la coincidencia9/9 describe la entrega revisada, no los bytes de esta nueva prosa.
Entrega privada aceptada121focales+6+2review y padre8probes/397hashes, tras corregir
P2 de segmentación SSE. Patch exacto9rutas `ffb311e86bfb933daa4337408bc1b59af15c6aa518da002c33354ad08f7e8bc7`
aplicado sin conflictos: Client baselinefcc1aecf y ocho rutas nuevas ausentes.
Artefactos/baseline completo en `/tmp/opencode/exagent-integration-mcp-qlq7ladh/`.
Nueva identidad ROOT377archivos (`integrated-manifest.json`): MCP121pases,
8probes reviewer originales intactos y adyacente Frame8+OTel69pases, todos exit0.
Formato global, compile forzado106 WA y diff-check exit0. FULL único nuevo:
1467pases/28excluidos,508.9s, WA48seed37556 exit0; prefijo environment.md,
EXAGENT_OFFLINE=1 MIX_ENV=test y build absoluto ROOT. Producto sin cambios después
de gates; recepción documental final aparte en final-manifest/delta y REPORT.
Delta exacto14rutas: nueve del patch byte-idénticas a entrega privada y cinco docs.
FULL1423/28 pertenece a la integración anterior;121+6+2privados no son gates ROOT.
Contrato en diseño8.40 y [documento MCP](r7-mcp-implementation.md), con recepción
actual y propuestas privadas históricas separadas. HTTP1-only app-owned confiable,
MCP2025-06-18, no redirect/replay, JSON/SSE terminal-aware y límites postdelivery;
sin detección fiable HTTP2 ni hard RAM upstream. C7 binding endpoint/principal
pendiente; interop SDK posterior acotada aceptada arriba. No cierre R7.4/A9/R7/G4 ni R6 completo.

**Integración Frame8 + OTel —2026-09-28, aceptada offline tras review integrada.**
Recepción del dictamen `/tmp/opencode/integration-review-dNfJQyRC/REPORT.md`
SHA `c58bcc93e5b4e68d05744d128daeeeb504b378541166588e15abb72f41ec75f7`:
review9oráculos+69focales ROOT exit0, source369/369 intacto, sin P1/P2 en alcance.
Estos78 casos son review independiente; no un nuevo FULL ni los145privados.
Patch privado corregido5a060902 integrado con hashes exactos en OTel y dos tests;
Frame8 runtime intacto. Docs6 consolidan ambas recepciones. Artefactos recuperados
`/tmp/opencode/exagent-integration-frame8-r7-xkdxkNR2/recovery/REPORT.md`;
baseline histórico preservado, diff tracked y lista untracked idénticos al recuperar.
Nueva identidad compuesta `integrated-manifest.json`: focal476pases/337.5s y9oráculos
OTel originales/0.4s exit0; formato global, compile forzado102 WA y diff-check exit0.
FULL único integrado1423pases/28excluidos,509.6s, WA48seed37556 exit0, con build
absoluto ROOT y prefijo environment. No cambios de runtime/tests tras estos gates;
recepción documental final identificada aparte en final-manifest/delta. Review de
integración recibida arriba; sin cierre R6/R7/G4.

OTel privado: owner145focales, reviewer145+9oráculos y padre9 intactos WA48seed37556
exit0. Review `/tmp/opencode/exagent-r7-worker-O6Cjkklr/review-validation/REPORT.md`
SHA2349fb541cfcfd664b562cea20b15156aca3d4722a47594ba0f45a55a1b1296e.
P2 previo struct Access/version1.0 conserva rojo7/9→verde9/9; adenda exige mapa plano
sin __struct__ y versión entera1. Sin spans administrativos ni métricas nuevas;
accounting lifetime no sumable. Langfuse referencia provisional; G4/backend abierto.

**Productor Frame8 accounting/control — aceptado offline2026-09-28.**
Review95 (55productor+33contrato+7probes), padre7intactos WA48seed37556 exit0;
source19/19 cotejado. `/tmp/opencode/frame8-review-20260928-fresh/REPORT.md`
SHA49eb910f4fe1e749f7c34772b27ca248acd17d4ef3ac86fc7355c6cfa41c7ee0.
Sin P1/P2 en alcance; no reinterpretación legacy usage/retry ni restore tools.
Mandato exacto aprobado en tasks/tool-evidence-producer.md del run nativo vigente.
Preflight/baseline preservados en `/tmp/opencode/tool-evidence-f180bea3/REPORT.md`.
Antes de editar runtime se detectó que CompositionRestore, fuera de la lista
autorizada inicialmente, rechazaba cualquier versión distinta de7 incluso completed sin tools.
Probe aislado:2/3pases,1rojo contractual, exit2 WA48seed37556; no es fixture Frame8
auténtica ni gate de productor/CAS. Se solicitó autorizar sólo la discriminación
7/8 de ese módulo conservando las exclusiones de tools/prefijos/batches.
Padre autorizó explícitamente el discriminador7/8; bloqueo resuelto. Productor/
validator8 implementados con observación independiente, negativa durable previa
a aplicación y partial persistente, control postsettle, reservas concurrentes y
legacy7 lifetime. Matriz auténtica CAS/decode/ACK/VM/crash y límites en implementación
R6. Primer FULL1397/1400/28 exit2 por expectativas/ubicación de fixtures, corregidos.
Gates finales owner: matriz55pases, focal combinado88pases, compile forzado102/formato/diff exit0;
FULL1409pases/28excluidos WA48seed37556 exit0,508.2s. Reserva prebatch con margen
revalidado en outcomes; timeout existente30ms intacto. Review recibida arriba.
Sin restore tools nuevo ni aceptación R6.

**Restore input0 aceptado offline2026-09-28:** review integrada+delta floors,
171/171 independientes WA48 y padre46/0 (input_restore+probe intacto), sin P1/P2
restante en alcance. Informe `/tmp/opencode/exagent-restore-floor-recheck-f199cb6f/REPORT.md`
SHA0cafcd64b571ab37b2b88f6bdf6eeffaef00670921a15e5f71701ce5a2f88a3d.
Sólo input0/completed data-only; no restore general/A→B/SQL/live/R6 completo.

**Corrección P1 restore input0 —2026-09-28, revalidada:**
review fresca rechazó la entrega anterior por perder permission_floor singular
actual de hoja. Probe intacto reproducido1/2rojo; fix mínimo conserva singular y
añade floor persistido a la conjunción plural.16regresiones integradas cubren
root/leaf×singular/plural×deny/ask×current/original, con orden de reglas e
inmutabilidad. Focal171/0 incluye probe original/equivalentes Frame7/codec,
permisos y legacy; compile99/formato0 y FULL1088/0/28 WA48 seed37556,214.0s.
Evidencia `/tmp/opencode/exagent-restore-floor-f19bf814/REPORT.md`. La aceptación
posterior está arriba; no se amplía la frontera restaurable.

**Restore input0 R6 — entrega owner2026-09-28, revisión pendiente:** recuperado
parcial interrumpido, Frame7 autoridad efectiva inmutable y seam interno
resume_composition_step para una hoja input/request0 sin operaciones; completed
data-only. Otros cursores, intents/approval/raw/atestación rechazan antes de callbacks.
VM nueva desde JSON, carrera CAS con barreras, owner death/recovery explícito,
floor/permisos/límites/deadline/budget y legacy7 cubiertos en matriz de
`r6-implementation.md`. Compile99/formato0, focal123/0 y FULL1072/0/28 WA48
seed37556 (205.0s). Siete probes intactos+legacy38/40: dos supuestos de fixture
Frame6 incompatibles con writer7; equivalentes Frame7 permanentes verdes, sin
alterar probes ni regenerar fixtures. Evidencia nueva en
`/tmp/opencode/exagent-restore-recovered-f19bf814/`. No restore general/A→B/SQL/live
ni aceptación R6 completa; la base paso único aceptada siguiente se conserva.

**R6 paso→hoja, aceptado offline2026-09-28:** dictamen independiente final
`/tmp/opencode/exagent-reserve-acceptance-f1a519/REPORT.md` SHA262a4a2f:
72pases exit0, siete probes intactos y límites exactos; sin P1/P2 restante en alcance.
Padre cotejó informe/hashes/delta y revalidó35pases (matriz+supplemental) WA48
seed37556, exit0. Acepta PASO ÚNICO, no restore ejecutable/A→B/SQL/live/R6 completo.
El detalle siguiente conserva evidencia owner y evolución; recepción única en§5.

**Corrección final de cardinalidad:**
Follow-up acotado del review integrado: <code>Record.tree_children/1</code> omitía Frame6 y
relajaba reservas sin finalizar la hoja. Añadido6 al mismo helper, sin nuevo formato.
Probe intacto rojo→verde; reservas5receipts/33800bytes restauradas,1019receipts y
JSON+cleanup exactos aceptados, invasión+1 rechazada. Owner158/0 focal/probes,
compile97/formato0 y FULL1043/0/28 WA48 seed37556 (195.1s). Evidencia nueva en
`/tmp/opencode/exagent-frame6-reserve-f1a381/`; revalidación aceptada arriba.
**Histórico previo al P2 de cardinalidad:** el review rechazó el hito1010 por
reserva concurrente y output tipado.
Unidad contractual posterior: Frame6/atestación output ligada a RequestData,
ToolReturn/Retry con procedencia y pareja current/comando sintéticos coherente.
Nueva evidencia en `/tmp/opencode/exagent-contract-f1a381/`, detalle en implementación
R6: owner73/0 matriz+seis probes intactos, focal integrado318/0, compile97/formato0
y FULL1041/0/28 WA48 seed37556 en193.2s. Review entonces pendiente;
no se atribuye aceptación a los verdes históricos siguientes.
Entrega previa: corregidos vínculo ToolReturn/outcomes↔journal en CAS/decode y limpieza exacta de
adhesión vacía tras fallo de capture/capacidad. Probes residuales intactos reprodujeron
3 rojos antes del cambio; focal ampliado272/0 WA seed37556 después. Incluye probes
originales y nuevos, fronteras/retención, owner death y guards de cleanup. Evidencia
en `/tmp/opencode/exagent-residual-f1a381/`; gate final1010/0/28 WA, max_cases48,
seed37556 (187.6s), compile95/formato exit0 y probes/focal final45/0 exit0.
No habilita secuenciador, run/resume ni aceptación R6 completa.

1. Elegir un objetivo funcional, marcarlo en curso y escribir su resultado esperado antes
   de modificar código. Reusar implementaciones/tests válidos; no reiniciar la base.
2. Revisar sólo sus fuentes, contratos y riesgos. Consultar documentación vigente
   de dependencias cuando cambie una integración; fijar la versión inspeccionada.
3. Para cambios observables, dejar decisión en diseño y migración en changelog/guía
   **antes de estabilizar la API**: problema, beneficio, alternativas, impacto y prueba.
4. Implementar una sección vertical utilizable; probar datos/efectos observables y
   controles negativos pertinentes. No considerar aceptación un mock de toda la feature.
5. Ejecutar focales afectados durante desarrollo y una suite integrada al estabilizar
   la vertical. Matrices completas ante cambios de integración/candidata, no por microhito.
6. Como máximo una revisión independiente del delta funcional acumulado. Corregir
   hallazgos con sus regresiones, sin re-review ni rerun rutinario del padre. R9 revisa
   integración/distribución y delta no revisado, no otra vez las unidades aceptadas.
7. Registrar evidencia y limitaciones aquí; actualizar estado sólo ante una aceptación
   significativa. Avanzar a la siguiente unidad sin pedir permiso rutinario para cada edit.

**Límites de inversión:** no nuevo framework de plugins, event sourcing completo,
parser por proveedor, cliente OTLP, motor distribuido o plataforma de evals por
comodidad. Usar release oficial y APIs públicas; no adaptación de fuentes upstream.
Un adapter público host debe ser pequeño y no reconstruir protocolos del proveedor.
No perseguir cero warnings ajenos ni reabrir la auditoría cerrada por inercia.
Si dos intentos no producen evidencia nueva sobre un bloqueo, cambiar de método,
acotar reproducción o pedir el dato preciso; no repetir el mismo gate esperando suerte.

Los nombres de módulos nuevos de abajo son orientativos. No son APIs publicadas;
el ejecutor elegirá firmas coherentes con la decisión documentada de cada unidad.

## R0. Preparación reproducible

**Objetivo:** comenzar sobre el trabajo real, sin perder WIP ni confundir evidencia
antigua con una ejecución nueva. Es un preflight, no otra auditoría transversal.

| ID | Trabajo / entrega | Aceptación |
|---|---|---|
| R0.1 | Inventariar HEAD, diff/untracked, nominal, lock y estado de gates. Identificar qué archivos contienen trabajo previo. | Registro recuperable; no reset/stash/clean ni checkout que pierda WIP. |
| R0.2 | Validar entorno aislado de `environment.md`, versiones efectivas y ownership de build. | Paths/toolchain observados; no reparación global de Hex ni secretos en logs. |
| R0.3 | Reproducir baseline offline pertinente y guardar contrato de partida para R1. | Comando/seed/pass/fail/excluded actuales; fallos nuevos clasificados antes de culpar al adapter. |
| R0.4 | Preparar registro de evidencia y lista única de accesos externos necesarios. | Proveedores/modelos/presupuesto, DB sintética y backend solicitados una vez; se puede seguir offline. |

**Fuentes:** AGENTS, estado, diseño2.1–2.3, verificación, entorno, mix/lock y CI.
**Salida histórica:** R1.1. Para retomar ahora, preflight breve de checkout/entorno
y gate R1.2; no repetir R0 completo ni inventariar Dragonex/WhoamAI.

## R1. ReqLLM como backend principal

**Recepción 2026-09-25:** dictamen fresco R1.5 `task_5b79c7a35e0c`,
`/tmp/opencode/exagent-r15-stock-review/REVIEW.md`: aceptable offline sobre TAR
`3c7867ad00661bd426e74e9f86a9f5440168d0bcdecfbff65c1950575fcdae42`,
173/173 exit0 y sin P1/P2 concretos pendientes; coordinador40 exit0 comunicado.
Se conserva suite owner751/0/28 seed37556 y consumidor48/0/0 de grafo fijo
copiado (no nuevo G5), lock `c20a0cb9…`. No es G2 ni cierre R1/C7.
Dispatch `task_08559dbb6a28` inicia sólo R1.3/6/7 del perfil `chat_tools_v1`:
reutilizar gates historia/settings y añadir evidencia compuesta de runtime/tools;
inventario preparatorio R1.8, sin retirada ni cambio de backend por defecto.

**Resultado owner R1.3/6/7:** cuatro oráculos nuevos, ningún cambio runtime/API:
continuation2 ligada a provider/model/endpoint, tool_choice auto|required efectivo
y Ecto/native preIO, dos compuestos ReqLLM stock TCP con delegación/Ecto retry,
Server stream, Session/ETS/savefailure/retry/restore, autoridad ancestral y OTel.
Compile80, focal16/16 y suite755/0/28 seed37556 exit0. Matriz criterio→test,
limitaciones, rojos de fixture e inventario mínimo de retirada en
`docs/archive/2026-09-25-r1-qualified-composition.md`. Revisión fresca recibida:
`task_990f3c2c9283`, dictamen aceptable offline, 4/4 e identidad del TAR final
`d2bfe978ba2d2906fd31be39378cdee971fac761239d6808319110001de4387d`, corrección
documental §5 cerrada y sin P1/P2 concretos pendientes. R1.8 por
`task_51127c5dd54e` dejó propuesta API/inventario antes de retirar código; dictamen
final recibido2026-09-26 según §5. Guards,
bounded postdecode/cleanup, unknown legacy v1/v2 y C7 pendiente permanecen.

**Objetivo:** sustituir responsabilidad propia de providers, no añadir otro modo
permanente. Referencia examinada1.24.0; resolver/aceptar versión y lock reales.
La [dirección](framework-direction.md) conserva hallazgos y fuentes del análisis.

| ID | Trabajo / entrega | Aceptación |
|---|---|---|
| R1.1 | Añadir dependencia en entorno aislado; comprobar API host estable, grafo mínimo y runtime; ADR del límite Model/ReqLLM. | Consumidor limpio resuelve/compila; sin dependencia Jido ni SDK/DB forzados. |
| R1.2 | Primero gate stock del sobre obligatorio genérico `{arguments: objeto}`; después integrar buffered/schema lógico sin prometer raw. Modelo/spec/instancia/gateway conservados. | ReqLLM real+transporte sintético; negativos cero efectos, vacío/no vacío válidos uno; schema/raíz/refs/strict/history/codec/output/autoridad según aceptación. No levantar guards antes de gate; stream se verifica junto a R1.4. |
| R1.3 | Perfiles explícitos, contenido/IDs/metadata permitida y codec/historia versionados con sobre exactamente una vez. | Mínimo Chat-compatible sin reasoning/provider-native; modelo→tool→modelo fiel, restore/compaction; excluir antes de IO paths que pierden metadata. Responses/Anthropic/Google por combinación, sin fallback silencioso ni todas obligatorias por catálogo. |
| R1.4 | Streaming una vista, lazy host, terminales y cleanup; preferir evaluar process_stream callbacks/Response final frente a events público. | Cero efectos incompletos; success/halt/error/EOF/timeout/cancel/owner kill cierran transporte/metadata. Deadlines/admisión/concurrencia y buffers propios postdecode chunks/bytes acotados/medidos; coste O(respuesta), sin hard RAM predecode. |
| R1.5 | Separar requests/intentos/tools exactos del host de tokens/cache normalizados/reportados y coste estimado; calidad/procedencia/disponibilidad, unidades y snapshots. | Cero normalizado no es observado ni heurística unknown; ordinary execution limitada por host sigue sin accounting; strict dependiente de datos ausentes rechaza. Cache/retries/evento-terminal/restore/hijos no duplican, migración Usage/OTel explícita. |
| R1.6 | Settings/tool choice/output/sobre/strict y retries; precedencia/auth ya textual conservada, subset no representable rechaza antes de IO. | Payload efectivo probado por perfil; no cambiar defaults/optional a required para strict en silencio; intentos host visibles, sin retries ocultos de efectos ni fallback wire/modelo. |
| R1.7 | Integrar run, stream_text, run_stream, hooks, scope, compaction, Server/Session, Store y OTel con nuevos contratos. | Paridad lógica/sobre/history/output/uso/cleanup; compuesto con efectos contados y consumidor del paquete, no extrapolar del tramo textual previo. |
| R1.8 | Migrar wrappers/gateways/extensiones y retirar transporte/adapters/helpers wire duplicados en la major tras aceptar perfiles requeridos. | Un backend general stock, Test/Model custom; inventario de retirada y migración de schema/history/codec/Usage/strict. No legacy general permanente; sin exigir todas las familias opcionales. |

**Decisiones obligatorias:**

- El sobre es hipótesis, no fix upstream. Validar sobre/schema lógico, hooks y
  args efectivos antes de autoridad/efecto; callbacks noop. JSON truncado o invalidez
  explícita jamás se reparan. Subset de refs/raíz/strict demostrado o rechazo preIO,
  sin rewriter general. Historia inválida no se vuelve válida al envolverla.
- Métricas upstream son orientativas con calidad/procedencia; no inventar presencia
  ni factura, ni heurística cero=unknown. La admisión host sigue siendo exacta/atómica.
  Datos ausentes no bloquean uso ordinario con límites host; solicitudes strict que
  dependen de ellos rechazan explícitamente, sin rebajar la API silenciosamente.
- Elegir una sola vista del StreamResponse; no enumerar eventos y después volver
  a materializar. No hard RAM predecode; sí límites propios postdecode/cleanup.
- ReqLLM no ejecuta nuestras tools ni administra aprobación/presupuesto. Capacidades
  ejecutadas en el proveedor se admiten antes de la request con política explícita.
- Delimitar tiempo total, pool/IO e intentos reales. Deshabilitar o contabilizar
  retries automáticos; no usar fallback de agente completo para un fallo parcial.
- Deprecaciones/floors sólo con impacto documentado; no elevar toolchain para ocultar
  warnings. Resolver los mínimos efectivos del grafo en vez de asumir el de ReqLLM.

**Archivos/fronteras:** `model.ex`, `message.ex`, `settings.ex`, `model_profile.ex`,
`models/`, `providers/`, `mix.exs`/lock, tests de provider/stream y fixtures TAR.
**Gate:** suite offline y consumidor mínimo/stream; revisión fresca de R1.4–R1.6.
La aceptación live pertenece a R8; todavía no se anuncia todo el catálogo soportado.

## R2. Contratos públicos del núcleo

**Objetivo:** cerrar ahora los puntos estructurales que eviten rupturas repetidas.
Conservar lo válido y corregir con una major coherente lo que limite casos generales.

| ID | Trabajo / entrega | Aceptación |
|---|---|---|
| R2.1 | Clasificar API estable/experimental/interna y revisar definición/run/resultado/error/contexto/evento. Diseñar estados `paused` sin implementar aún Store. | Un mapa público pequeño; mismo significado sync/stream/runtime; no aliases cosméticos ni modos de resultado divergentes. |
| R2.2 | Mensajes, proyección wire y codec versionados: args lógicos/sobre, contenido y continuación cualificados. | Roundtrip IDs/datos/orden; historia previa migra o rechaza explícitamente, nunca envolver inválidos ni fallback; provider incompatible falla preIO. |
| R2.3 | Ecto-tool con mismo sobre validado; JSON Schema nativo separado sólo donde cualificado; retry contabilizado. | Vacío válido/no vacío, inválido, null/embeds, refs/strict/schema no representable y retry sync/stream; Ecto autoridad final, sin reparación que legitime efecto. |
| R2.4 | Tool efectiva tras hooks: validación, allow/ask/deny, callable, batch, timeout y error de efecto incierto. | Denegación antes de efecto; hooks no cambian identidad ni amplían ancestros; cada call tiene outcome. |
| R2.5 | Revisar Capability/DI y selección de modelo/tools por request. Mantener estado/errores consistentes si falla un hook. | Tests de orden, aislamiento, error previo/posterior y contexto real entregado; sin segundo sistema de plugins. |
| R2.6 | Formalizar extensiones Model/Tool/Store/PubSub/policy y negociación de capacidades. | Un consumidor externo implementa Model y tool sin APIs privadas; soporte desconocido no se convierte silenciosamente en sí. |

**Prerrequisito de salida:** ADRs de mensajes, resultados pausados y capacidades
están escritos antes de R4/R5. No es un permiso para rediseñar todas las structs.
**Gate:** contratos core/tool/schema/event, paridad de superficies y snippets públicos.

## R3. Runtime, contexto y coordinación

**Objetivo:** ownership e identidad al estilo de los patrones útiles de Jido,
aplicados a Server/Session existentes en vez de envolver otro AgentServer.

| ID | Trabajo / entrega | Aceptación |
|---|---|---|
| R3.1 | Identidades de agente/conversación/run/request/participante e intentos; correlación y lifecycle público. | IDs estables donde corresponde, intentos distinguibles, terminal único por owner vivo, late events aislados. |
| R3.2 | Cola, busy/queue_full, steer/follow-up, deadlines y cancelación de descendientes. | Dos callers, saturación, timeout y muerte brusca: orden y cleanup observados; cola volátil descrita como tal. |
| R3.3 | Scope: contadores host/admisión atómica, autoridad ancestral, métricas estimadas con calidad/availability e identidad; restore por datos. | Competencia por una request; ordinary execution sin accounting y strict rechazado explícitamente cuando falta; snapshots/retries/hijos sin doble suma ni unidades confundidas. |
| R3.4 | Proyección/compaction y límites de entrada/salida/payload; sobre wire e historia lógica separados. | Historia canónica/codec intactos, call/result pareados y sobre una vez; límites propios postdecode e historia medidos, sin promesa hard RAM upstream. |
| R3.5 | Session single-writer y políticas, join/leave/handoff/restore, referencias confiables y namespaces de consumidor. | Turnos humanos/agentes y cambios concurrentes coherentes; mismo ID en namespaces distintos no mezcla datos. |
| R3.6 | Contratos de extensión del runtime para integración Phoenix/jobs. | Ejemplo mínimo de eventos e interrupción; nunca se equipara PubSub a cola durable ni reinicio OTP a replay seguro. |

**Archivos:** Server, Session/policies, ExecutionScope, RunStream, Compaction,
Event/PubSub y pruebas de secuencias/ownership existentes.
**Gate:** secuencias finitas con oráculo de efectos/estado y carga smoke relevante.
No scheduler distribuido, Pods ni hibernación automática obligatoria en esta fase.

## R4. Persistencia que permita continuar con seguridad

**Objetivo:** conservar checkpoint confirmado y añadir los mínimos atómicos que
necesitará C7. Guardar datos y progreso, nunca una pila Elixir o callback serializado.

| ID | Trabajo / entrega | Aceptación |
|---|---|---|
| R4.1 | ADR de datos durables: conversación, ejecución/continuación, aprobación y outcomes de efectos. IDs, revisiones y versiones separados. | Schema explícito, datos mínimos, referencias a definiciones confiables; sin secrets/pids/funs ni snapshot que elija módulo arbitrario. |
| R4.2 | Extender Store con capacidades para guardar transición y reclamar revisión de forma atómica; decidir transaction/CAS del adapter. | Dos claimants no ganan; conflicto explícito; store que sólo admite snapshots rechaza continuación antes de efectos. |
| R4.3 | Adapter ETS para semántica local y Postgres durable con migraciones propiedad de la app. Conservar modo DB-free. | Misma conformidad de API, rollback/conflictos observables, ETS etiquetado efímero; DB real se acepta en R8. |
| R4.4 | Revisión dirty/ACK/retry-save y recuperación de writes interrumpidos; lectura de snapshots v1/v2 ya soportados. | Save fallido no confirma éxito ni reejecuta tool/change_fn; corrupción/futuro/mismatch no sobrescribe estado válido. |
| R4.5 | Claim/owner/attempt/fencing para rechazar resultados de owners obsoletos; política de trabajos in-flight inciertos. | Crash entre claim/efecto/save preserva incertidumbre; expirar un lease no da permiso para repetir un efecto externo. |
| R4.6 | Retención, borrado explícito por namespace, estado diagnóstico y backup/restore documentados. | Cleanup no elimina una aprobación activa ni cruza scopes; migración/restore probados con datos sintéticos. |

**Contratos a decidir antes de código:** granularidad de transacción; identidad de
idempotencia; qué write es ACK durable; fencing y recuperación tras pérdida del owner;
versionado de definiciones; política de retención. Usar callbacks de capability
opcionales cuando sea suficiente; no fingir CAS mediante load+save separados.

**Gate:** conformidad Store y fallos intercalados; revisión fresca. La transacción
Store no vuelve transaccional la API externa que llama una tool.

## R5. Aprobación persistida y continuación acotada (C7)

**Objetivo:** una ejecución puede quedar esperando decisión humana, liberar sus
procesos y continuar una sola vez por revisión aceptada, incluso tras reinicio.
La decisión del usuario incluye esta capacidad en la v2; no se rebaja a un callback
bloqueado en memoria para cerrar la fase.

| ID | Trabajo / entrega | Aceptación |
|---|---|---|
| R5.1 | Máquina de estados y API: pendiente/decidida/reclamada/en ejecución/completada/denegada/expirada/cancelada/incierta; transiciones legales. | Tabla de transición, terminales e invariantes; firmas/errores/versiones en diseño y migración. |
| R5.2 | Pausar antes del efecto con tool/args efectivos validados, hash de payload, call ID, policy/definición y progreso del batch. | `paused`/approval event sólo tras save confirmado; cero efecto de la call pendiente y sin proceso bloqueado necesario para recordar la petición. |
| R5.3 | API de approve/deny/cancel/expiry, correlación y contexto de actor proporcionado por la app confiable. | Decisión repetida idempotente; decisiones opuestas/revisión obsoleta/actor no autorizado rechazadas; ningún LLM se autoaprueba. |
| R5.4 | Resume desde plantilla confiable: rehidratar tools/deps, revalidar schema/permisos actuales y reclamar continuación. | Reinicio de VM con DB sintética, dos resumers concurrentes y cambio de policy/definición; sin ampliar autoridad ni repetir pasos confirmados. |
| R5.5 | Pausa en batches/delegación/composición: guardar outcomes ya completados, presupuesto y árbol lógico; alcanzar frontera sin IO propio en vuelo. | Hijo pide aprobación, hermanos completan/se cancelan según política explícita, root retorna paused; al continuar no hay doble uso ni tools huérfanas. |
| R5.6 | Resolver crash con efecto incierto: estado inspectable y reconciliación/retry explícito con idempotencia de aplicación cuando proceda. | Crash antes/durante/después de efecto: nunca retry ciego; registrar resultado recuperado sin simular rollback ni exactly-once. |
| R5.7 | Eventos y stream: terminal de pausa, nuevo stream al continuar, estado disponible por consulta; UX ejemplo sin dependencia web obligatoria. | Pérdida de PubSub no pierde aprobación; consumidor puede reconectar; cola posterior no salta una ejecución pendiente inadvertidamente. |

**Precisiones de contrato:**

- La aprobación autoriza la llamada exacta, no una tool cualquiera con argumentos
  nuevos; modificación de args requiere nueva decisión. La policy vigente puede
  restringir más al reanudar; bytes persistidos no amplían autoridad.
- No guardar contexto de OTel, GenServers, task refs ni secretos para rehidratar.
  Deps/auth provienen de callbacks/configuración confiables del host.
- Persistir deadlines/expiraciones con semántica válida tras reinicio; tiempos
  monotónicos de una VM no son timestamps portables. Definir qué tiempo cuenta
  durante espera humana para no expirar ambiguamente el presupuesto del run.
- Un stream terminado con pausa no revive: la continuación abre otro consumo
  correlacionado al mismo trabajo lógico y un intento nuevo.
- El claim impide dos decisiones/resumers activos para una revisión; no garantiza
  una sola escritura externa ante caída después del efecto. Ese caso se expone.

**Gate:** escenarios A5–A7 de aceptación, diario de efectos, muerte real de owners
y restore en nueva VM; revisión fresca antes de anunciar C7 implementado.

## R6. Composición multi-agente

**Objetivo0092026-10-01:** Flow11 router confiable y paralelo acotado implementados
con ordered outcomes, fail_fast/collect, max32 ramas/concurrency32(default4),
resultados JSON separados64KiB y journal Scope/CAS/C7 únicos. A8offline cruza dos
VMs/crash Dfinal anteswrapper, completando sin repetición de fuentes/historia.
Selector/merge admitidos sin resultado tras VMcrash quedan uncertain sin replay ni
refund; owner Model muerto conserva el mismo guard. Native span parentage público
tool→delegation→D y Flow→branch probado. ADR8.44 y R6 implementation registran
causas/oráculos/rojos. Matriz final73/73,149.3s y compatibilidad puntual10/9 11/11,
10.2s, exit0 en fuente post-fixes. Previa183/183,155.2s, fuente pre-findings.
Review única009 cerrada: P1 drain approval concurrente y dos P2 de plazos corregidos
por el dueño, con casos known/unknown y ACK perdidos, sin segunda revisión.
recetas R6.4, SQL/A8 y candidato/FULL se reciben separadamente sin rerun rutinario.

**Recepción vigente2026-10-01:** secuencia/restore9 y C7 aceptados offline; contratos
y CAS10 aceptados internamente, incluido agotamiento/reserva compuesta. Completed y
legacy7/8/9 conservados. Producer/restore10 y delegación real con C7 quiescente y
recuperación entre VMs tienen evidencia ejecutada4/4 y matriz26/26. Integración
completa terminó1543/2093pases con550rojos de retry y fixtures/oráculos históricos.
La única review detectó dos P2:corregidos6/6; regresión20familias cerrada784casos
distintos (legacy9 auténtico/ACK10/runtime10),13rojos intermedios corregidos/verificados.
Sin FULL final global nuevo de001 ni aceptación general R6. Router/fan-out/fan-in
son el nuevo009 indicado arriba. Evidencia/límites en implementación R6 y CURRENT vigente.
Los hitos inferiores conservan evidencia y pendientes históricos de su fecha.

**Nuevo hito interno2026-09-28 — paso único, parcial:** seam ExAgent→Writer que
confirma input/enlace real step antes de ejecutar el loop hoja original y confirma
output/cursor después, con mismo Scope/journal/CAS/fila. Frame5 y hojas Frame3,
root0operations; Frame4 vacío y fix de preflight del padre conservados. ACK input
bloquea IO, ACK output retry sólo datos. Inspección desde bytes distingue pendiente
y completado, pero **no hay reanudación ejecutable de hoja interrumpida**: falta
persistir/restaurar el piso de autoridad raíz. No Composition.run/resume público,
A→B, delegado ask/resume ni aceptación C7 composición. Evidencia propia/delta en
`/tmp/opencode/exagent-r6-step-f1a965/REPORT.md`; ver propuesta y ADR8.38. Review
independiente del nuevo delta pendiente. Los hitos inferiores conservan su evidencia
original; la aceptación/fix posterior de raíz vacía figura en la tabla de recepción.

**Actualización de revisión/recuperación2026-09-28:** la review independiente
detectó P1 (completion sin evidencia Model ligada) y P2 (ticket retenido tras
rechazo preattach). Correcciones recuperadas tras fallo del proveedor del worker,
todavía pendientes de revalidación independiente:56focales/probes originales/tool
real/MCP verdes, compile95/formato0 y suite habitual **1001/0/28 WA max_cases48**,
seed37556,184.8s, exit0. Fixture MCP separa handshake default+ready de request50ms;
runtime MCP intacto. Esto resuelve el gate concurrente pendiente de abajo, pero
no acepta el paso ni R6. Evidencia en
`/tmp/opencode/exagent-blockers-f1a4bc/RECOVERY.md`; rojos originales conservados
en `docs/orchestration/2026-09-27-native-f1ace1/tasks/r6-step-review.md`.

Evidencia original de este delta:13tests nuevos, focal107/0 WA, compile95/formato/diffcheck0;
suite completa994/0/28 WA **max_cases1**, seed37556. Gate habitual48 pendiente:
dos suites993/1/28 por el mismo timeout del test MCP.ClientTest:140, aislado3/3.
No se tocó MCP ni se considera resuelta su causa; no convertir el verde serial en
aceptación del gate concurrente. Logs y freeze separados en el informe del paso.

**Hito adicional2026-09-28:** apertura/claim de raíz estructural vacía implementados
en el Writer/Checkpoint/Transition/Store actuales, Record2/execution2 y Frame4
estrictamente vacío, snapshot composition1 sin Model. JSON/load/get y callbacks
negativos, segundo claimant, ACK perdido, fencing y J+cleanup:8tests nuevos,
focal92/0, compile95, suite979/0/28 WA seed37556 exit0. Evidencia
`/tmp/opencode/exagent-r6-root-f1a965/REPORT.md`. Sin hojas/step links/secuenciador,
sin run/resume público ni cierre R6/A8/C7 composición. Review independiente pendiente.
La propuesta detalla los campos/operaciones rechazados hasta el siguiente hito.

Hito parcial2026-09-28: raíz estructural interna ExecutionScope sin Model, con
admisión/contabilidad ancestral existente y restore Scope2 sin operaciones propias
ni repricing. Ocho tests nuevos, focal54/0, compile94 y suite971/0/28 WA seed37556
exit0; informe `/tmp/opencode/exagent-r6-structural-f1aae/REPORT.md`. Sin cambio de
formatos legacy ni Writer. NO secuencia durable: siguen pendientes snapshot/Frame
discriminados, step links, Writer/seam de hojas y run/resume/input/output/C7. No
bloqueo técnico demostrado; entrega parcial, no cierre R6.2–3 ni A8.

Histórico de la primera subunidad: ADR8.38 y propuesta
`docs/development/r6-implementation.md`, secuencia durable A→B con delegado de B
pausado. Constructor/binding definition1 implementado y focales verdes; sin
ejecución/pausa de composición ni gates runtime aceptados. Router,
paralelo y cierre R6 siguen pendientes.

**Objetivo:** resolver flujos habituales sin escribir un graph engine universal.
Reusar el run y scope aceptados; Session sigue coordinando participantes/turnos.

| ID | Trabajo / entrega | Aceptación |
|---|---|---|
| R6.1 | ADR de composición: secuencia, routing explícito y fan-out/fan-in acotado; agente como paso o tool. | API mínima y resultado común; no confundir grafo de ejecución con historial ni con topology de procesos. |
| R6.2 | Implementar composición y resultados parciales con orden de merge determinista y políticas fail-fast/collect explícitas. | Ramas desordenadas, una falla, límite compartido y cancelación; contabilizar y conservar todos los efectos observados. |
| R6.3 | Integrar pausa/continuación: definition ID/version confiables, cursor y outputs de pasos confirmados. | Secuencia y rama delegada pausadas/restauradas; no persistir funciones ni repetir pasos finalizados; cambios de definición rechazan o migran explícitamente. |
| R6.4 | Recetas genéricas: extracción tipada, supervisor/especialistas y pipeline con revisión humana. | Ejecutables desde paquete, con tests deterministas de decisiones/efectos; no reglas de una app real en el core. |

No incluir DSL de grafos arbitrarios, scheduler distribuido o todas las estrategias
ToT/GoT/ReAct por paridad comercial. No añadir retries automáticos de un workflow
completo. Si una nueva abstracción no simplifica las recetas, revisar su necesidad.

## R7. Observabilidad e integraciones

**Objetivo:** operar y extender el paquete sin acoplarlo a un dashboard o framework.

| ID | Trabajo / entrega | Aceptación |
|---|---|---|
| R7.1 | Una instrumentación por operación con contexto ReqLLM; contadores host separados de uso normalizado/estimado y calidad/procedencia/unidades. | Correlación run/tool/child/request/checkpoint; availability preservada, cero normalizado no observado; sin duplicar subtotales/coste/spans ni traces cruzadas. |
| R7.2 | Ruta OTLP operable, procesador/exporter y límites/errores documentados; reevaluar componentes propios sólo con evidencia. | Tipos/partial-success/fallos/cleanup reales; backend lento no bloquea al agente; pérdida acotada observable. |
| R7.3 | Trazas de pausa y continuación e integraciones Langfuse y Opik igualmente cualificadas, mandato2026-10-02. | A10 nativo/API/UI aceptado en ambos: dos intentos correlacionados, aprobación/save fallido y recuperación; no span abierto durante días. Recibos separados en§5, mismo oráculo12casos/248attrs. |
| R7.4 | Consolidar MCP cliente stdio y añadir cliente remoto Streamable HTTP mediante dependencia mantenida o adapter pequeño. Elegir por evidencia antes de implementar transporte. | Tools externas siguen validación/permisos/C7; auth por conexión, sesiones, timeout/cancel/late reply y cleanup en transportes aceptados. |
| R7.5 | Recetas Phoenix.PubSub/LiveView y job externo; recuperación de estado, streaming y approvals por APIs públicas. | Consumidor sin Phoenix sigue funcionando; actor/autorización resueltos por app; un job reintentado no autoriza replay de effects. |
| R7.6 | Receta retrieval/memoria externa como tool/Capability y diagnóstico de configuración mínima. | Dos espacios aislados, referencias/payloads acotados y contenido no confiable sin autoridad system; sin vector DB obligatoria ni motor RAG propio. |

Seguir [backend](backend-evaluation.md) para las dos integraciones aceptadas y sus límites.
Proveedor-native MCP/tools no sustituye nuestro cliente ni hereda mágicamente el
control de tools locales. Elegir explícitamente qué capacidades se admiten.
No adoptar un paquete deprecado por aparecer en la comparación antigua.

### Integración R7 recibida — 2026-10-01, alcance acotado

Objetivos002/005/006/008 y revisión única011. El harness portátil ejecuta los
cinco perfiles SDK MCP2.2.0 originales sin editar el SDK:38requests únicos,
10effects y cierre de5peers/4listeners. Recibo final
`/tmp/opencode/exagent-v2-codex-t6qgpstl/mcp-sdk/exagent-mcp-sdk-a2fq1cx3/report.json`,
SHA256`ad351d306b4d43c37848fd006790f4c670b0b4e3bc6ad57f453d603d879b0ca9`.
Es evidencia de esos perfiles, no nuevos casos por la ejecución posformato.

El binding C7 MCP liga destino/principal host, protocolo/transporte y digest de
URL pública; sesiones/headers/secretos no se persisten. Cambio de target/principal
rechaza antes de IO, misma identidad permite rotación de credenciales. Doce rutas
integradas byte-idénticas; focal combinada11/11,exit0, sin skips, después de001,
sin repetir150/SDK. Recibo combinado SHA256
`3f75e5c98b90b638db4d582f28fb7fda9223e452a0777cddc02babf3281dc6fd`,
en `mcp-integrated-c5epccv5/receipt.json` del mismo lote. Design8.43 y
[guía del binding](../../guides/recipes/mcp-continuation-binding.md) describen migración y límites.

Dictamen único `r7-review/REPORT.md`, SHA256
`f12f36815a00232539de9dad28d606ea9c5c6bd22e5b83f8e912a4d7bc040f38`:
un P2 de excepción privada en retrieval; ningún otro P1/P2 concreto en el perfil.
El dueño lo corrigió en la frontera del callback y regresó error devuelto,
excepción, throw y exit capturable: una búsqueda,request1/tool1 por fallo,
ToolReturnfailed y detalle privado ausente. VM privada exit0, sin re-review;
`r7-review/retrieval-owner-fix.log`. Fuente de receta corregida SHA256
`8949b1365eb5e9901135df8111c5eba03a9db2dbe72af37c70d2bc1e040a75fa`.
Retrieval mantiene dos espacios sólo host y cotas3hits×2048bytes. El job público
usa get/run/decide/resume y los duplicados pending/completed no añaden IO.

Esta recepción acepta esas unidades offline acotadas. No cualifica por sí sola
OAuth/TLS/cancel/reconnect/chaos con SDK, protocolos nuevos, servicio retrieval,
Oban/LiveView reales, SQL, TAR final o G4. Las referencias MCP declaran identidad
confiable; no autentican el peer ni la correspondencia de unas credenciales.
Los siguientes consumidores prueban las recetas contra frameworks reales y la
candidata. La ruta OTLP004 tiene8casos+C7+3ciclos privados;010 prueba Collector
oficial temporal→HTTP antes de una nueva ola backend admitida.

## R8. Cualificación de producción

**Objetivo:** demostrar los perfiles del alcance con la candidata, no extrapolar
desde tests offline o el número de modelos del catálogo.

| ID | Trabajo / entrega | Aceptación |
|---|---|---|
| R8.1 | G2 del mínimo Chat-compatible sin reasoning/provider-native; otras familias/modalidades/gateways por capacidad anunciada. | Modelo/versión/endpoint/API/config fijos; tools/sobre/Ecto/stream/history/error/uso real; presupuesto autorizado. Ninguna aceptación por catálogo ni fallback silencioso. |
| R8.2 | Postgres real para Store, continuaciones/approval claims y migraciones; restart/backup/restore. | Revisión/outcomes sobreviven nueva VM; claims concurrentes, caída/timeout DB, retry-save y recuperación incierta observados. |
| R8.3 | Consumidores TAR independientes: mínimo, runtime, durable, extensible e instrumentado. | Mismo hash; instalación sin checkout/symlink, API pública, grafos opcionales y casos A1–A10 pertinentes. |
| R8.4 | Carga/aislamiento: streams lentos, saturación, owners efímeros y pausas; admisión/deadlines/retención propia postdecode. | Umbrales previos en chunks/bytes/concurrencia, coste upstream O(respuesta) e historia descritos; conteos completos, cero contaminación y cleanup medido, no hard RAM predecode. |
| R8.5 | Matriz runtime/deps y CI portable offline + jobs externos opt-in. | Mínimo declarado y combinaciones publicadas verificadas; CI remoto sobre revisión exacta, artefactos por fase y TAR incluido. |
| R8.6 | Matriz pública y guía operativa: capacidades soportadas/limitadas/no verificadas, límites, configuración, diagnóstico y recuperación. | Cada afirmación enlaza a evidencia; excluidos no pasan; perfiles que requieren DB/backend no se aceptan con fixtures. |

Targets tras resolver R1.1: Elixir1.18/OTP28 y1.20/OTP29; `llm_db` obligatorio
exige1.18 y sustituye el objetivo inicial1.17/OTP27 (decisión autorizada, diseño8.15).
Fijar patches y registrar ejecuciones en R1/R8; no implica soportar cualquier par.
Los gates A1–A10 y G1–G6 se detallan en [aceptación](production-acceptance.md).

## R9. Candidata, revisión y publicación

**Estado2026-10-02:** la implementación requerida tiene fuente y evidencia
cualificada en§3. La pasada única R9 de integración/distribución está cerrada:
seisP2 corregidos mediante recibos owner, sin segunda review. El
preview final incorpora documentación/soporte posterior a019, manteniendo los
contratos runtime y lock. G4 visual está aceptado; CI remoto exacto impide anunciar el cierre
de todos los gates; los diagnósticos estrictos upstream permanecen visibles.

| ID | Trabajo / entrega | Aceptación |
|---|---|---|
| R9.1 | Congelar alcance e identificar candidata: revisión + WIP/hash, lock, manifiesto, changelog y migración1.x→2.0.0. | Ninguna feature requerida pendiente; APIs/snippets/docs actuales; los ejemplos no dependen de secretos/paths del host. |
| R9.2 | Una revisión de integración/distribución y delta aún no revisado, siguiendo `docs/prompts/testing-review-final.md`; resolver hallazgos sin re-review. | Sin defectos propios bloqueantes; correcciones prueban fronteras afectadas y generan nueva identidad de candidata. Reutilizar evidencia de capacidades ya aceptadas. |
| R9.3 | Gate integrado final de distribución y operación, guía de upgrade/rollback y lista de límites conocidos. | TAR candidato y evidencia corresponden al mismo contenido; ready-to-release claramente separado de publicado. |
| R9.4 | Con autorización expresa: bump2.0.0, commit/tag/push/publicación según alcance autorizado; reconstruir/verificar artefacto final. | El TAR final se vuelve a identificar/probar; instalación limpia del publicado coincide con lo aceptado. |

La solicitud actual prepara el plan y fija el objetivo2.0.0, no autoriza publicar
ni modificar consumidores. Sin permisos de R9.4, terminar como **lista para
versionar/publicar**, nunca como «v2 publicada». Una revisión de fuente no demuestra
por sí sola fiabilidad de la release instalada.

## 4. Bloqueos externos y reglas de escalado

| Bloqueo | Qué necesita el ejecutor | Trabajo independiente disponible |
|---|---|---|
| Providers reales | Modelos/endpoints y presupuesto total/concurrencia autorizados; credenciales por canal seguro | Fixtures de integración, contratos, docs y consumidores offline |
| DB | Postgres sintético aislado, namespace, permisos de migración/destrucción de datos de prueba | Conformidad Store, errores y CAS con fixture local |
| Observabilidad | Instancia/proyecto Opik, versión, endpoints y acceso a API/UI con datos sintéticos | Transporte local y spans/privacidad/recursos |
| Gap upstream ReqLLM | API pública de release oficial suficiente para el perfil | Gate pequeño, excluir perfil afectado/seguir release futura; sin fork/patch/parser privado |
| Gap MCP/OTel | API pública suficiente o corrección acotada/versionada | Reproducción de frontera y otras unidades |
| CI/revisión final | Revisión disponible en remoto y autorización Git necesaria; revisor fresco | Gate local, candidata no publicada e inventario de delta |
| Publicación | Permiso expreso para las operaciones release | Entrega lista para versionar/publicar |

Bloquear sólo la unidad afectada. Un bloqueo que impide una garantía obligatoria
no puede convertirse silenciosamente en «limitación aceptada» para cerrar v2:
proponer el cambio de alcance al usuario con impacto. Diseño8.22 ya aprobó los
límites y métricas revisados, no otros recortes. No usar ningún fork/patch/vendor,
monkeypatch ni API privada ReqLLM como salida de un bloqueo.

## 5. Registro por subunidad y relevo

Las casillas/estados viven aquí. Los informes técnicos pueden añadir evidencia,
pero no una segunda lista de trabajo. Al cerrar una unidad, registrar:

Toda subunidad empieza pendiente mientras no tenga un registro explícito. Añadir
una fila al iniciarla y actualizarla al verificar/bloquear; el estado de fase sólo
cambia cuando se cumplen todas sus condiciones de cierre.

| Subunidad | Estado | Evidencia / siguiente acción |
|---|---|---|
| Revisión crítica adicional027 | Cerrada e integrada;1P1/4P2 corregidos | Tres scopes disjuntos sobre026: C7 multirronda8/8 y restore previo sin replay; subtotal sparse5causales+25adyacentes; ownership/rollback/privacy OTLP seis controles privados y4 rutas portadas. Fuentes finales cotejadas por SHA; lock intacto. Sin re-review/paid/cloud. Diagnóstico14s retirado por oráculo insuficiente. Identidades y límites en CRITICAL-REVIEW del checkout; derivada posterior se sella aparte. |
| E2E consumidor real028 | Cerrado:18 escenarios aceptados externamente | `exAgentTest/chat_app` migrado a ReqLLM stock; GPT-4o-mini/OpenRouter. Ola inicial13/18 y cinco repeticiones causales, diagnóstico06 conservado;40admisiones/USD1.00 reserva de60/USD1.50, input16KiB/10messages/output512. Siete grupos cerrados y fuentes por ola;18 verdes suman36requests/13efectos, no único18/18 inicial ni factura. Driver review única3P2/12controles y admisión offline entre dosVMs. Nuevo bug Frame/instrucciones System corregido:3regresiones strict+45adyacentes, sin formato/lock nuevo. Consumer precommit15offline/18excl/exit0; `.env` y modelos preservados. Lote múltiple06 sin aceptar, finalsecuencial;17 consulta completed administrativa. Guía real-consumer-e2e y E2E-ACCEPTANCE del checkout. Sin Git/bump/Hex; CI remoto pendiente. |
| R1/R8.1 G2mínimo | Cualificado2026-10-01 sobre019 | GPT-4o-mini/OpenRouter chat_tools_v1,14/14,17admisiones/3efectos; reserve0.425USD/billingnull. Receipt525b4d71…f979d. Sin más paid IO. |
| R4/R5/R6/R8.2 G3real+A8 | Cualificado2026-10-01 sobre019 | PG17.4,14fases,29hijoscleanup, SHOW5s, ACK perdido/dosVMs/restart/Flow/backup. Receipt3ad0613e…bfd8; driverfix exacto importado. |
| R6.4 recetas | Verificado2026-10-02 sobre019 | typed/router/review humana y completed inerte; source5c681b7b…9fdb5, recibo81727513…6aec. Efecto/mapper una vez. |
| R7/R8 frameworks+SDK | Cualificado2026-10-01 sobre019 | LiveViewTest/Oban SQL6/6+crash73/recover0 y SDK5/5. Sin browserJS/HA/OAuthTLS ni protocolos adicionales. |
| R7.3/R8 G4 Langfuse | Aceptado2026-10-02 en perfil A10 | Pareja nativa33spans/667attrs/12usage API; UI autenticada12observaciones/248attrs y cinco capturas. ReceiptAPI4fb95d1a…6c825/UIa2058c08…d8f3; cero reruns Producer/Collector/Model. |
| R7.3/R8 G4 Opik | Aceptado2026-10-02 en perfil A10 | Candidata025, tehsuso/exagent,18+15spans/5POST/33ACK, API4GET2786ms/33rows/667attrs/12usage. UI12casos/248attrs y siete vistas reales inspeccionadas; recibo e0a9be73…3e0f9. Mismos criterios que Langfuse, sin certificar estabilidad de UI. Fallos500ms/1s y navegación/captura preservados; perfilHTTP3s finito. Registro checkout OPIK-ACCEPTANCE. |
| R8.3–5 consumidores/CI | Runtime56PASS; strict RED; remoto pendiente | Ocho grafos1.18.4/OTP28 y1.20/OTP29. Report6505474c…1bd4. Warns oficiales clasificados; CI conserva sus exits y precisa autorización Git exacta. |
| R8.4 G6finito | Cualificado2026-10-01 sobre019 | 18rows+2soaks+saturación64/cap32, cota lote8/máximo observado2; receipta2f63d9b…cef49. TestModel/cleanup medido, sin SLO/soak prolongado. |
| R9/G1 candidata | Preparada2026-10-02; CI remoto pendiente | FULL2157/28sin fallos/exit1warnings; corrección136focales exit0/0warns; ExDoc104HTML/0enlaces propios rotos. Revisión única1/1 cerrada y preview documental; no publicación. |
| R6.3 evidencia activa Frame9 | Aceptada offline acotada2026-09-29, vigente | Final/resuelto/accounting aceptado/control completo, ownprefix/outputretry/success y approvals consumidas, misma resume API. Owner FULL1845/28/1410.3s exit0/compile109WA/formato/diff0,55=25+30; review40existentes+4propios,9+306identidad; padre9hashes y mismos4probes4pases/16.7s exit0. Informes/SHA en implementación R6. Rojos owner54/55 y review3/4 preservados. No mixed/raw/uncertain/delegación/router/paralelo/R6 general/SQL/live/producción. Siguiente: research sólo lectura delegación+C7 quiescente/mixed-control. |
| R6.3 C7 secuencia primer batch todo-pending | Aceptado offline acotado2026-09-29, anterior a evidencia activa | Pausa ACK raíz/hoja proyectada, halt C, dos decisiones host, nuevo claim y resume VM; prefix/counters/budget/refund exactos. Owner FULL1790/28/1121.2s; review271existentes+7propios/compile108WA/formato/diff0, identidad15+303; padre15hashes y mismos7probes7pases/13.2s exit0.57owner=43+14. Informes/SHA y provenance en implementación R6. Sin atomicidad preadmisión mixed, general R6/raw/delegación/router/paralelo/SQL/live/producción/MCPprincipal. Próximo trabajo de ese hito: investigación sólo lectura. |
| R6.3 recuperación ready9 acotada | Aceptada offline2026-09-29, antes de C7 | Empty/between/input sin operaciones y terminal seguro, prefijo inerte, claim ACK/deadline/guard postintent. Owner FULL1733/28/967.8s, review29+113+3, padre6hashes y mismos15probes/12.6s exit0; evidencia en implementación R6. C7 se acepta en la fila superior; resto de batch/output-retry general permanece abierto. |
| R6.2–3 secuencia durable Frame9 | Aceptada offline acotada2026-09-28 | Composition.run N pasos, único Scope/Writer/claim/budget, mapping confirmado y refund raíz final; completed data-only, lifetimes7/8 y subsets single-leaf9 conservados. Owner FULL1673/28/885.2s exit0, review62+5copia+2terminales; padre26hashes y mismos7probes7/7 exit0. Identidades en implementación R6; rojos históricos intactos. Pendiente restore activo multileaf/C7 composiciones/rawuncertain/delegación/router/paralelo/R6 general/SQL/live. |
| R7.4 interop SDK independiente | Aceptada offline acotada2026-09-28 | Python mcp2.2.0; stdio2024-11-05, HTTP2025-06-18 JSON/SSE session/stateless, text tools localhost. Owner5/review5 mismos casos sin skips, identidad ROOT/copia cotejada; informes/hashes/límites en§3. Harness portable pendiente; no OAuthTLS/cancel/reconnect/chaos/C7binding/protocolo2026/otrosSDK/multileaf/SQL ni cierre R7.4/A9/R7/G4. |
| R6.3 Frame8 final/control/prefix | Aceptado offline acotado2026-09-28 | Single-leaf con prefijos continuables y batch actual final/resuelto; sin replay ni doble accounting, host/preparación vigentes. Review50distintos (43+3+4), padre3probes intactos exit0/9.3s/source12/12; REPORT326c054b y owner74024782 identificados en§3. Owner compile107/focal261 (99nuevos)/MCP37/FULL1568pases28excluidos716.8s exit0 separados; FULL fallidos preservados. MCP delta test-only causal de dos órdenes, runtime intacto. Raw/uncertain/no-control/rejected/omitted/legacy7tools/approval-retryplans/delegación/A→B fuera. R6 general y SQL/cloud/live abiertos; siguiente unidad por propuesta contrastada. |
| R6 productor: contadores runtime-owned en hooks Model | Aceptado offline2026-09-28 | Seis campos restaurados tras cada capability; transforms legítimas/mapas genéricos intactos. Review124focales+8probes, padre8probes intactos WA48seed37556 exit0;15/15hashes/delta cotejados. Informe `/tmp/opencode/runtime-counters-review-f1815c1c/REPORT.md` SHA68b62e7780418bb22870da58dc875ce5a5e27ace75b92369743b1e4ef80a4f1a. Owner rojo4/matriz44/focal371/FULL1354pases28excluidos482.0s WA48seed37556/compile101/formato0 separado. Legacy retry/usage siguen ambiguos, sin evidencia durable nueva ni apertura restore/R6. |
| R6 integridad histórica batch/usage | Batch aceptado offline2026-09-28; usage BLOQUEADO | Validación Frame común de cardinalidad histórica/actual por request. Review141focales+4probes, padre4probes intactos WA48seed37556 exit0,13/13hashes/delta cotejados. Informe `/tmp/opencode/final-tools-review-fresh-20260928/REPORT.md` SHA54643917143e985b07d8c2ad712890c627a354b48cfb5c456646e73e81b7d301. Owner compile101/focal357/FULL1310pases28excluidos WA48 seed37556 exit0/formato0 separado. ToolReturn.usage no se serializa/hashea: falta evidencia independiente por call; no inventar cantidades. Red-final1/3pasa: usage/retry siguen rojos conocidos. Guards/counters intactos, no aceptación restore/R6/SQL/live. |
| R6.3 cadena output atestada | Aceptada offline2026-09-28 | Runtime sólo CompositionRestore; atestación actual success/retry tras N respuestas Model confirmadas sin batches/tools, Record/consumidores intactos. Review208focales+7probes, padre7probes intactos WA48seed37556 exit0; delta leído/manifiesto17/17 cotejado. Informe `/tmp/opencode/output-chain-review-f186a998/REPORT.md` SHA81fb2bb19acabcde880cbb6912ca4d9dcb45440ff7913bc005e5d500db7981ed. Owner rojo5/matriz134/focal578/compile101/formato0/FULL1287pases28excluidos WA48 seed37556,468.9s exit0 separado. Historia mixta/VM/CAS/ACK/crash/corrupción/autoridad/retención. TextoN sin atestación/batches/incertidumbre/A→B fuera; no cierre R6/SQL/live. |
| R6.3 primera response textual | Aceptada offline2026-09-28 | Frame7 response1, un Model confirmado y una operación, host text/tool; mismo loop/Writer/Scope, sin nuevo IO/mapping/after_model/Ecto ni repricing. Review169/0 con matriz37 final y pisos/input0; padre37/0 WA48, manifiesto11/11 cotejado. Informe `/tmp/opencode/exagent-text-review-f19634a3/REPORT.md` SHAe33afbafb943d5a8fd03533064f7e0eba53cab6fe5b99a0608cdd8d7f2fd4a0c. Owner compile99/formato/FULL1125/0/28 WA48 seed37556,258.8s. Probe suplementario reviewer no ejecutado no cuenta como evidencia. No formato nuevo, atestaciones ejecutables, restore general, A→B ni R6/SQL/live. |
| R6.3 primera atestación output retry | Aceptada offline2026-09-28 | Partes exactas sin validar args1, configuración HOST postclaim una vez/cache efímero y descriptor exacto/fingerprint; request NUEVA admitida actual∩original y consumo durable en begin_effect. Review167focales+5probes, padre5probes intactos WA48 seed37556 exit0, hashes11/11 y delta cotejados. Informe `/tmp/opencode/output-retry-review-f18c726f/REPORT.md` SHA97f98a0148ff5956d7d59699975c9d5e27a778888428057b7a3444b40e087cd7. Owner matriz58/0, focal297/0 antes2tests finales, compile101/FULL1211pases28excluidos WA48 seed37556,363.8s,exit0 separado. Agotamiento Retry.content; protección fail hasta append. Restore posterior bloqueado salvo completed/tokens data-only; loop vivo normal. Sin formato/token/motor nuevo ni cierre R6/SQL/live. |
| R6.3 output succeeded portable | Aceptado offline2026-09-28 | Frame7 response1 con una atestación succeeded, binding versionado preclaim y descriptor data-only; partes exactas una vez por loop/Writer sin Ecto/reflexión/Model/hooks/siblings ni nueva resolución. Resultado JSON; ambas omisiones conservan errores. Review109focales+5probes, padre5probes intactos exit0; hashes11/11 y delta cotejados. Informe `/tmp/opencode/output-success-review-astra-20260928/REPORT.md` SHA5b27e6e620f7e6409d02dca0dfb0244ab25f161a8f78df831a3bde2a2d7aca1b. Owner focal197/compile100/formato0/FULL1153pases28excluidos WA48 seed37556,290.2s,exit0 separado. FULL histórico interrumpido con3fallos boundary conservado, causa desconocida; verdes posteriores no la prueban. No retry/raw/general/A→B/SQL/live ni R6 completo. Siguiente: output retry confirmado. |
| R6.3 restore input0 | Aceptado offline2026-09-28 | Frame7 autoridad efectiva inmutable, current∩original y claim fresco; VM nueva/carrera CAS/completed data-only. Review171/171 tras P1 floor singular corregido; padre46/0, hashes/delta cotejados. Owner FULL1088/0/28 WA48/compile99/formato. Informe `/tmp/opencode/exagent-restore-floor-recheck-f199cb6f/REPORT.md` SHA0cafcd64. Dos probes antiguos incompatibles con writer7 permanecen rojos históricos; equivalentes7 verificados independientemente. Sólo input/request0 sin operaciones y completed; siguiente response/evidencia confirmada, no A→B/delegado/SQL/live/R6 completo. |
| R6.2–3 paso único integrado | Aceptado offline2026-09-28 | Frame5/6, input/link antes IO, output después, evidencia Model/tool/Retry/output y cleanup pre-write. Review integral más delta mínimo Record.tree_children6:72/0 independientes con siete probes intactos; padre35/0 WA48, hashes cotejados, sin P1/P2 abierto. Owner158focal/compile97/formato/FULL1043/0/28 WA48 seed37556. Informe final `/tmp/opencode/exagent-reserve-acceptance-f1a519/REPORT.md` SHA262a4a2fa5649e73a5187ff54667aadbc4912d385320da875ccdf94285f74841. Reservas5receipts/33800bytes;1019/1020 y8MiB/+1 verificados. Restore sólo inspección; siguiente piso autoridad raíz y ejecución desde bytes. No A→B/delegado/SQL/live/R6 completo. |
| R6.2–3 persistencia raíz vacía | Aceptada offline2026-09-28 tras corregir preflight | Record2/execution2/Frame4 empty+StructuralSnapshot1 sin Model raíz, mismo Writer/CAS/Store; todavía no admite hojas. Owner92focal/compile95/suite979pases28excluidos WA. Review encontró P2: reapertura preflight contra proyección nueva; padre reprodujo dos rojos y corrigió para usar record persistido, focal94 WA/formato0. Revalidación independiente28/0 (5probes+23focales), SHA11/11 cotejados, sin hallazgos pendientes: `/tmp/opencode/exagent-r6-review-f1a844/REPORT.md` y SHA256SUMS-recheck. CAS/ACK data-only/claim/conflicto/receipts/deadline conservados. Resta enlazar hojas, inputs/outputs confirmados y secuenciador; no A→B, nuevaVM/SQL composición ni R6 completo. |
| R6.2–3 raíz Scope estructural | Base aceptada offline2026-09-28; secuencia posterior aceptada arriba | Mismo ExecutionScope con raíz sin Model/operaciones propias y Scope2 sin cambio de formato; loops hoja/admisión/autoridad ancestral/restore JSON sin repricing. Owner8tests nuevos/focal54/compile94/suite971pases28excluidos WA seed37556; MIX_BUILD_PATH absoluto necesario para test existente nuevaVM, sin cambiar producto. Review independiente54focal+probes marker/restore/legacy, formato y7/7 hashes, sin hallazgos: `/tmp/opencode/exagent-r6-scope-review-Zikgjb/REPORT.md`. Freeze deltaea290d7b. Ese hito no incluía Writer/Frame/Record ni Composition.run/resume; persistencia y enlaces step se integraron después. |
| R8.1 smoke final congelado | Aceptado subset live2026-09-27 sobre ef308 | Continuación nativa EL LISTO: GPT4omini OpenRouter tools_stream/native_stream/length_stream3/3 exit0,4admisiones/1efecto inocuo/USD0.10reserva bajo8/USD0.50, concurrencia1/retries0. Terminal length real con15deltas/0efectos; no prueba obediencia textual ni Luna. REPORT `/tmp/opencode/native-smoke-live-f1ace1/REPORT.md` SHAd30ba225d964696e619f2b8e5fbb7288e43314b8976f46e774074c5b4a4e12e2, hashes/resultados/ledger verificados por padre; fuente324 intacta. Uso normalized, factura desconocida. Incidente previo de copia build rompió enlaces relativos: causa/fixture3/3 y cotas negativas verificadas sin cambiar producto. No nueva matriz14casos, no aceptación del delta R6 ni release. |
| R6.1 / primera vertical R6.2–3 | Constructor/binding aceptado offline; secuencia posterior aceptada arriba, R6 general en curso | ADR8.38 y r6-implementation.md. new/binding/validate_binding sin callbacks, definition1 canónico≤64KiB/255 pasos, límites exactos y corrupción rehashed. Review fresca detectó P2 struct truncada→KeyError; padre reprodujo15/16 y corrigió patrón, focal adyacente50/0/0 WA seed37556/formato0. Revalidación independiente16/0 y119 probes sin excepciones, sin hallazgos concretos restantes: `/tmp/opencode/exagent-r6-review-zR92CG/REPORT.md`, fuente000831f5/test4a3a370d. En ese hito no había run/resume y Record2/Frame4 eran propuesta; seam y ejecución secuencial fueron aceptados después. Restan recuperación activa multileaf/C7 composiciones, delegado, router/paralelo y SQL A8/live. No cierre R6. |
| R8.1 regresión live habitual | Harness portable7files75af aceptado tras review offline | test/support/openrouter_qualification checkout-only: --live/ledger nuevo/fingerprint/casos/modelo/caps80/USD5/concurrencia1/retries0, entorno privado.6executables exactos entrega56bf; proof75af/verification23db owner y review172e verifican optin64/fixtures/reuse/budget negativo sin LLMonline. Comandos mantenidos en verification.md; autorización permanente para cambios relevantes, no tests pagados por defecto ni otro framework. |
| R1 prioridad terminal incompleto | Aceptada offlinedda4 tras review fresca; distribución final identificada aparte | ADR8.37: finish público fallido manda, partial válido existente o nil, sin codec/usage inventada; success sigue guards. Rojo→focal74, compile93/suite947/0/28 WA owner; independiente55focal/2probes16TCP/native2 y review172e sinP1/P2. No cualifica length_streamLuna13/14 ni convierte tool_calls enlength. Recepción/artefacto consolidado en archivo none/binding; sin nueva suite por prosa. |
| R1 / C7 modo none y binding estático | Aceptado offlineb609 tras review fresca; G2 separado acotado | ADR8.36: none/caps veraces/opción pública/max_tokens único, continuation3/Frame3/Abort2/binding4KiB. Review SHA dfc4e158:compile93/focal93/probes4, sin P1/P2. Owner suite946/0/28 WA, focal45, snippets9/docs verdes; fuente final44b9 y TAR e50b con consumidores6/177/32/15. Tree2 auténtico/root1/J/data-only/abort conservados. G2Luna comunicado13/14, length_stream no cualificado; delta terminal posterior tiene review propia. Registro docs/archive/2026-09-27-reasoning-none-binding.md; no aceptación universal ni reuse de G5/admisión2a74. |
| R1.2 / R1.4 admisión final | Aceptada offline por coordinador tras review fresca2a74 | Diseño8.35: diagnósticos conservados/error no nil rechazado, sobre/schema/autoridad intactos. Independiente focal60+probes6, sin P1/P2 concreto; REVIEW SHA7ec91a94. Owner focal74/compile92/suite933/0/28/snippets9/docs y consumidores6/164/30/15. Coord verificó fuente final08e55/manifest a8ebba/TAR3c180; runtime/tests iguales a2a74. Esta recepción documental posterior no cambia esos artefactos ni relabela G5ba17. Registro docs/archive/2026-09-27-final-argument-admission.md. |
| R8.2 / G3 recepción final | Perfil real PostgreSQL17.11 READ COMMITTED aceptado, incluido fix4b89 | Coordinador msg_12a78ba009d5:21casos distintos más VM/DBrestart/red tras COMMIT/backup29 envelopes; probes RLS/trigger exactos rojo2→verde0, cleanup realizado. No todos los despliegues SQL ni aceptación C7 independiente. Evidencias/hashes en docs/archive/2026-09-27-external-gates-receipt.md. |
| R7.3 / G4 comparación | APIs aceptadas; Langfuse referencia provisional, G4 completo abierto | Ambos74spans/15trazas, parentesco/accounting/privacy recuperados. Langfuse conserva IDs/tipos; Opik requiere correlación. Relay de captura nativa no certifica exporter→cloud directo; UI, lifecycle/exporter y gaps pausa/approval/attempt pendientes R7, sin runtime nuevo. Registro de recepción27sept. |
| R8.3 / R8.5 / G5 local | Resolución limpia y consumidores locales aceptados; G5 completo pendiente | TARba17, nuevaHex/ReqLLM1.24,6/44/9/12 contratos, procedencia117 módulos/perfil y bootstrap mínimo limpio. CI remota exacta/finalR6R7/matriz restante pendientes; propuesta4 archivos NO integrada. No atribuir este gate al delta4b89 posterior. Registro de recepción27sept. |
| R8.1 / G2 mínimo | GPT4 mínimo aceptado; extensión acotada concluida, length_streamLuna abierto | REPORTfinal5b542ee1: gpt4omini14/14 source2a74 y2regresionesstream b609; Luna none13/14 b609, no length_stream; GLM5.3Flash/DeepSeek4.1Flash sólo1texto buffered cadauno source2a74, tools bloqueadas.40admisiones/7efectos/USD2.37reserva(no factura),0retry/concurrencia1. Endpoint OpenRouter/API/perfiles exactos en reporte; no G2 universal ni falsa cualificación3modelos completos. Delta terminal autónomo no cambia el rojoLuna. Recepción/hashes en archivo none/binding. |
| R5 / review C7 final | Framework aceptado offline, con SQL4b89 separado | Dictamen final /tmp/opencode/exagent-r5-review/final8b3b/REVIEW.md: sin nuevo P1/P2 concreto; compile92/probes5/recovery12/binding2/integración11 e identidad310/115. Coordinador acepta source8b3b + SQL4b89, no TARba17 que aún conserva SQL viejo; no G2/release ni aceptación automática de nueva admisión. Las filas R5 inferiores conservan la evidencia de sus checkpoints anteriores a esta aceptación integrada. |
| R8.1 / G2 ejemplos | Corrección documental y defaults de tests acotada | Diagnóstico G2 task_62f2220c6ec1/ctx_87a1152ecb1a: ReqLLM1.24 exige temperature float. Tres ejemplos stock, snippet y dos defaults de real_providers_test usan0.0, sin alterar aserciones/coerción runtime ni cierre G2; ownerfix no ejecuta tests pagados. |
| R5.1 | Raíz parcial aceptada offline | ADR8.34, frame/ledger/writer root y J sobre sourcef8b542f6. Review task_0ee986f3992e:compile85/probes10/focal35/adyacentes27 e identidad291 exit0; cuatro P2 cerrados. Máquina/árbol completo y C7 integral pendientes. |
| R5.2 | Raíz parcial aceptada offline2026-09-26 | Coordinador msg_90820eaf8d7d acepta sourcef8b542f6/manifestb62f73c5, no prosa posterior. Review causal cierra4P2 de6a65; owner compile85/suite850/0/28 seed37556 y probes exactos10/10 seed92626. Matriz docs/archive/2026-09-26-r5-root-progress.md; no C7 completo ni distribución. |
| R5.3 | Raíz parcial aceptada offline | API host get/decide approve/deny/cancel/expire, binding/revisión/actor/receipts y competencia en raíz; integración final del árbol/Server/Session pendiente. |
| R5.4 | Implementado/verificado offline por owner; pendiente review integrada | Reader root1 real; Frame2/Scope2 y grafo/journal/approval bidireccional, actual/original por ancestro, dos resumers. Dos VMs nuevas rehidratan árbol depth2 desde disco test-only,11 entradas de journal una vez y coste10→43 sin repricing; no SQL/G3. P2 inverso reproducido/corregido por owner, sin revalidación independiente. |
| R5.5 | Implementado/verificado offline por owner; pendiente review integrada | Árbol9, compuestos4 y fronteras/fallos7 verdes; writer/fila únicos, sin callable padre ni falso efecto delegado. J72268/J−1 preIO, JSON+cleanup8MiB y receipts1024 exactos. Último compile92/suite921/0/28 seed37556 exit0; mismos bytes producción de a371. Consumidores candidato115:6/106/30/12, grafo fijo copiado, no G5 limpio. Matriz docs/archive/2026-09-27-c7-owner-matrix.md; fuente/TAR finales fijados en manifest. |
| R5.6 | Implementado/verificado offline por owner; pendiente review integrada | Model3 incluye dos hijos inciertos reconciliados separadamente; retry/HTTP9, actor/stale/1vs1.0/CAS/cadena/muerte/activo/expiry, riesgo histórico y retención. Faults before/after nodefinish/raw/final/Model intent y reserva exacta adicional retry; key real stock buffered/stream sin dedupe prometida. Suite921 exit0 y perfiles de paquete en matriz; review bloqueada, no aceptación C7. |
| R5.7 | Base Server/Session aceptada; composición árbol verificada owner, pendiente review | Base f394/6499 aceptada por msg_95f14728b813; esa revisión no cubre R55. Nuevos públicos prueban árbol+stream/cola/eventos, restart Server+Session, turn completion una vez, deny/cancel/reset y native por nodo; consumidor runtime106 exit0. Fixture OTLP task337bf intacta. Suite921/0/28; aceptación C7 integrada bloqueada por reviewer, sin SQL/live/G5 limpio. |
| R4.1 | Aceptada offline tras review integrada | ADR8.33, record1 y snapshot público1–4; sourcecdd2/TARac54/manifest1488. Independiente compile80/focal33/snippets9/deltas279/TAR103 exit0, sin P1/P2 concreto. Owner803/0/28 y consumer186 siguen evidencia owner. Registro: docs/archive/2026-09-26-r4-integration.md. |
| R4.2 | Aceptada offline tras review integrada | Capabilities fail-closed, CAS/receipts actor/payload, carreras ETS y guard legacy preefecto; runtime/tests revisados preservados. |
| R4.3 | Aceptada offline y perfil G3 real acotado | ETS efímero, Postgres fila única y DDL app-owned. Recepción G3 arriba acepta PG17.11 READ COMMITTED, CAS/rollback/locking y fix4b89; no todos los despliegues SQL ni C7 independiente. |
| R4.4 | Aceptada offline tras review integrada | Dirty seam exacto, ACK perdido y retry sólo persistencia; legacy1–3/4 y omisión R3.4 intactos. Runtime C7 sigue R5. |
| R4.5 | Aceptada offline tras review integrada | Claims/fences/receipts/lease y crash intent/outcome conservan incertidumbre; no replay ni permiso nuevo por receipt antiguo. |
| R4.6 | Aceptada offline y perfil G3 real acotado | Reserva encoded/scan/prune; G3 verifica backup/restore29 envelopes, retención y conflicto ante DELETE suprimido, con cleanup de infraestructura terminado. Límites del perfil en recepción27sept. |
| R2.1 | Diseño aceptado offline tras review | Diseño8.28: mapa público/experimental/interno, resultado/errores/contexto/eventos y ADR paused común con IDs/progreso/outcomes. Pausa sólo diseñada para R4/R5; no runtime C7. |
| R2.2 | Base aceptada offline tras review | Envelope1/continuation2/accounting1/Server snapshot3, rechazo historia tool sin marker y binding/proyección/codec preservados; ningún hueco nuevo de formato demostrado ni bump preventivo para native. |
| R2.3 | Aceptada offline tras revalidación independiente2026-09-26 | Diseño8.29 y preparación native tras hook preadmisión; Ecto final, guards y sobre intactos. Review task_f955b8e8ea60/ctx_cd5ed6947704 cierra P2 sin P1/P2 pendientes: compile71/focal32 seed92624, fixture anterior1/3→actual3/3; coordinador17/17 seed37556 e identidad93/253 exit0. Owner suite707/0/28 y consumidor80/0/0 fijo; TARf6b549f5/source7eb34210. Gate_60c09b5f327e aceptado; registro docs/archive/2026-09-26-r2-output.md. No G2/G5 limpio/C7. |
| R3.1 | Base aceptada offline gate_115377365ca5 | Diseño8.30 namespace/identidad/eventos/topics; review task_529ac64dfe7e sin P1/P2 sobre TAR29e35296/source643ade77, compile73/focal38/probes5/snippets9 independientes. Owner718/0/28 y consumidor91/0/0 fijo; nuevo delta R3.4 requiere otra review. |
| R3.2 | Base aceptada offline gate_115377365ca5 | Secuencias/ownership y smoke16 namespaces/48 terminales/16 queue_full aceptados. Cola volátil, steer siguiente run, caller timeout no cancela. R3.4 añade ACK y migra race con barrera de recepción antes de terminal, no fake ACK ni no-op después del terminal. |
| R3.3 | Aceptada offline, incluido delta contable R3.4 | Scope/admisión/ancestros/quality/restore; Usage y costes acotados, ledger de errores y replay contable corregidos sin repricing. Review task_d3420f865920 cierra cuatro P2 sobre source05a02459/TAR8775e665. |
| R3.4 | Aceptada offline tras revalidación independiente2026-09-26 | ADR8.32, snapshot4/omitted-v1 y ACK; cuatro P2 cerrados en source05a02459/TAR8775e665: compile74/probes6/focal85 independientes, owner suite755/0/28 y consumidor128/0/0 fijo. Gate_1a7cfef26f1f autoriza integración R4; evidencia y límites en docs/archive/2026-09-26-r3-retention.md. Sin hard RAM predecode ni G2/G5 limpio/C7. |
| R3.5 | Aceptada offline gate_115377365ca5 | Store.scoped/codec key-payload namespace/kind/ID, nil legacy, single-writer/refs/restore y aislamiento A/B aceptados en review fresca. Store/RuntimeIdentity/Session sin delta en R3.4; no CAS/C7. |
| R3.6 | Aceptada offline gate_115377365ca5 | Receta pública Local/Phoenix adapter/eventos/abort/jobs-checkpoint sin dependencia obligatoria; snippets9/9 owner e independientes. No aceptación de backend Phoenix/jobs externo ni replay OTP/PubSub durable. |
| R2.4 | Aceptada offline tras review | Rojo público antes del fix: identidad before-tool universal, callable preIO, contexto correcto y fallo previo not_executed; batch/outcomes/autoridad/IO incierto conservados. Diseño8.27. |
| R2.5 | Aceptada offline tras review | Selección ejecutable por request, preparación previa, DI aislada y secuencia exacta hooks; before/post errores conservan límites confirmados. after_model mantiene transformación confiable preadmisión. |
| R2.6 | Aceptada offline tras review | Defaults tools/JSON false, texto básico sin profile operativo; custom/Test declaran sólo tools implementadas. Consumidor público Model/tool positivo/negativo/error posterior pasa63/0/0 desde TAR6e0585bc con grafo fijo copiado, no nueva resolución/G5 completo. R2.3 native sigue unidad separada. |
| R0.1 | Verificada | HEAD7f25b33 + WIP documental/manifiesto (14 modificados, 8 untracked) preservado sin reset/stash/clean; nominal1.3.0; lock37 líneas sha256 `f99728b5…`. Registro en `docs/archive/2026-09-21-r0-baseline.md`. |
| R0.2 | Verificada | Prefijo de environment.md con tooling aislado existente; Hex2.5.1/Elixir1.20.0/OTP29.0.5 efectivos, exit0; sin reparar el Hex compartido ni config global; cero builds concurrentes sobre este repo. |
| R0.3 | Verificada | Compile forzado75 fuentes exit0; suite seed37556 **655/0/28** (excluidos:22proveedores+6Postgres); formato y `git diff --check` exit0. Baseline nuevo sobre `7f25b33`, no la cifra histórica de la auditoría. |
| R0.4 | Verificada (preparación) | Registro fechado sólo en checkout + lista única preparada y entregada al coordinador (providers R8.1, Postgres sintético R8.2, Opik R7.3, CI/publicación). Ningún acceso externo autorizado; destinos concretos pendientes. |
| R1.1 | Verificada (frontera offline) | ReqLLM1.24.0 y mínimo1.18 por `llm_db`; review fresca recibida. Evidencia inicial pre-Mint en `docs/archive/2026-09-21-r1-1-reqllm.md`; follow-up Mint1.10.1 autorizado y verificado con bytes nuevos en `docs/archive/2026-09-21-r1-buffered.md`. Sin Jido/SQL/SDK; no cierre R1. |
| R1.2 | Buffered parcial aceptada offline; review fresca recibida | Review Astra `task_16e800274a86` acepta subset buffered sin P1/P2 concretos pendientes; P2 deadline revalidado independientemente. TAR51f36adc, compile79/suite715/0/28 son evidencia de esa unidad, no del stream nuevo. Registro: `docs/archive/2026-09-22-r1-envelope.md`; dictamen resumido en el registro R1.4. G2/R1 completo siguen pendientes. |
| R1.3 | Perfil mínimo aceptado offline; dictamen final recibido | Chat explícito codec2/envelope1: gates de lógica/IDs/orden/JSON/Server/compaction e historia no versionada reutilizados; nuevo oráculo continuation ligada a provider/model/endpoint preIO. Suite755/0/28 y review fresca ctx_c6cf985f5f8c:4/4 nuevos, identidad runtime/TAR y sin P1/P2 runtime; corrección de esta tabla cerrada sobre TARd2bfe978. Google/Anthropic/Responses tools siguen cerrados; no G2 ni aceptación por catálogo. |
| R1.4 | STREAM PARCIAL offline aceptada2026-09-25 | Review fresca `task_dbfcf7b3c823`,123 casos propios/0 fallos y53 focales coordinador. Perfil Chat explícito process_stream público, frontera buffered común, guardian/registro/ACK/close y límites64KiB/1MiB/4096; compile80/suite735/0/28. Registro histórico conserva los dos P2 y sus correcciones/revalidación en `docs/archive/2026-09-22-r1-stream-adapter.md`. No G2 ni R1 completa. |
| R1.5 | Aceptada offline; dictamen final fresco recibido | Diseño8.25: Usage.accounting v1, ModelProfile.accounting_quality, strict/estimated con bound ancestral, Server snapshot3, cobertura dimensional/coste independiente y metadata no aditiva. Review `task_5b79c7a35e0c`:173/173 exit0 sin P1/P2 concretos pendientes sobre TAR3c7867ad; coordinador40 exit0. Compile80/suite751/0/28 seed37556 y consumidor48/0/0 fijo copiado, no G5 nuevo. Registro `docs/archive/2026-09-25-r1-qualified-accounting.md`; recepción documentada en el registro de composición. |
| R1.6 | Perfil mínimo aceptado offline; dictamen final recibido | Settings/precedencia/auth/gateway, retries0/no redirects/repairfalse y strict no cualificado preIO conservados y reejecutados; nuevo oráculo tool_choice auto/required según params/Ecto y native preIO. Suite755/0/28 y review4/4 nuevos sin P1/P2 runtime; cierre documental TARd2bfe978 confirmado. No knob público adicional ni aceptación native R2.3. Evidencia actual `docs/archive/2026-09-25-r1-qualified-composition.md`; suite691/opciones12 permanecen históricas. |
| R1.7 | Composición mínima aceptada offline; dictamen final recibido | Dos nuevos escenarios ReqLLM stock TCP: tools/delegación/Ecto retry/hooks/Server stream/Session/ETS/savefailure/retry/restore/OTel; efecto1, denegación ancestral0, contadores host exactos, normalized/estimated y sin replay al guardar/restaurar. Suite755/0/28, consumidor50/0/0 fijo copiado (no G5), review4/4 e identidad runtime/TARd2bfe978 confirmadas; matriz y límites en `docs/archive/2026-09-25-r1-qualified-composition.md`. No C7/G2. |
| R1.8 | Perfil mínimo aceptado offline; dictamen fresco recibido2026-09-26 | Diseño8.26 y propuesta aceptada antes de retirada:9 módulos duplicados retirados, resolve/1–2 stock/spec/custom/Test y auth por instancia, guards intactos.88 tests legacy retirados con oráculos reubicados,13 nuevos: compile71/focal48+36/suite680/0/28 seed37556 exit0; snippets8/8 y probe público14 invariantes. Review `task_a7e85474a9ef` acepta TAR6a2eb6aa, compile71 y focal6/6 propios/owner, sin P1/P2 concretos pendientes. P2 de prosa cerrado: siblings wire borrados stock no son detectables; calls inválidas visibles invalidan batch0efectos. Cierre documental26Sep preserva AST funcional y tests/config/mix/lock; nuevo TAR y gates se identifican en `docs/archive/2026-09-25-r1-retirement.md`, sin atribuir review de esos nuevos bytes. No G2/R1 completo/C7. |

**Registro histórico previo al dictamen R1.4 del2026-09-25:** sin delta runtime, compile80, suite735/0/28,
focal53/53 (incluidos ambos probes del reviewer anterior) y formato exit0 con
tooling aislado existente y seed37556. Evidencia nueva `r14-recovery-*`, separada
de la ejecución previa; review independiente de recuperación `task_dbfcf7b3c823`
pendiente. Artefacto/grafo fijo y límites constan en el registro R1.4.

**Aceptación fresca R1.4 recibida2026-09-25:** review `task_dbfcf7b3c823`,
123 casos propios/0 fallos, y53 focales del coordinador exit0: STREAM PARCIAL
offline `chat_tools_v1`, sin P1/P2 concretos pendientes en ese alcance. TAR
`12e46f416f40fa4f73f3fe8dd8eca513d9061087b131ed2c29a68c8fccd62128`,
smoke46/0/0 con grafo fijo copiado (no G5 nuevo); compile80/suite735/0/28
son la evidencia R1.4, no una verificación R1.5. El estado anterior se conserva
como registro de la recuperación previa al dictamen.

**R2 base reanudada y verificada por owner (2026-09-26):** misma task/dispatch,
pausa de transferencia levantada por msg_5df327664b3d. Compile forzado71, focal98,
suite687/0/28 seed37556, formato/snippets8/8/ExDoc y consumidor63/0/0 exit0;
evidencia, rojos e identidad artefacto final frente al TAR runtime probado en
`docs/archive/2026-09-26-r2-base.md`. Review fresca recibida task_28d681ef6334:
compile71/focal54/probes6 seed82619 exit0, sin P1/P2; coordinador focal38 exit0.
Acepta TAR482e26a3/source1eefe618, no bytes posteriores. Siguiente: R2.3 separada. No cerrar
R2 completa sin ella. R1 mínimo offline aceptado se reutiliza; G2 sigue en R8.
R3/R4/R5/C7 no iniciados por este dispatch. Mantener guards, sin reauditar R0/Jido
ni atribuir cifras históricas a nueva candidata.

```text
ID y estado: pendiente | en curso | bloqueada | verificada
Objetivo y contratos afectados:
Revisión/estado WIP, versión y lock:
Decisión y cambios (rutas):
Pruebas: comando, runtime, seed, exit, pass/fail/excluded:
Escenario/oráculo y controles negativos relevantes:
Revisión fresca cuando corresponda:
Artefactos/hashes y limitaciones:
Bloqueo exacto y forma de desbloquear, si existe:
Siguiente unidad ejecutable:
```

No persistir sólo paths temporales que puedan desaparecer: conservar resumen,
comandos, hashes y decisiones en repositorio; logs grandes al archivo fechado.
Al cambiar de contexto actualizar [handoff](handoff.md), detener recursos propios
y dejar identificado lo que falta, sin prometer ejecución fuera de una sesión activa.

## 6. Correspondencia histórica y estado de planificación

| Plan anterior | Ubicación nueva |
|---|---|
| H1 alcance/contratos | Alcance v2, R0 y R2; evidencia H1 conservada en archivo |
| H3.0 ReqLLM | R1 |
| H2 observabilidad | R7.1–R7.3 + aceptación R8 |
| H3 providers/Store | R4 y R8.1–R8.2 |
| H4 consumidores | R8.3, con ejemplos desde R2/R3/R6/R7 |
| H5 candidata/CI | R8.5–R8.6 y R9.1 |
| H6 revisión/publicación | R9.2–R9.4 |
| C7 antes diferido | Incluido por decisión expresa; R4/R5 |

**Registro2026-09-21:** roadmap detallado preparado por petición del usuario;
C7 incluido tras aclaración. Todas las fases runtime están pendientes. Baseline
histórico en [estado](../../status.md); ninguna cifra antigua acepta ReqLLM, C7 o v2.

**Registro2026-09-21 (activación):** mandato activado por dispatch Orca; R0.1–R0.4
verificadas sobre HEAD `7f25b33` con WIP intacto (evidencia en
`docs/archive/2026-09-21-r0-baseline.md`). Baseline reproducido655/0/28
seed37556 en Elixir1.20/OTP29 con prefijo aislado; sin cambios de fuentes, deps ni
lock. Siguiente: R1.1.

**Registro R1.1:** ocho dependencias añadidas al lock; ninguna previa actualizada.
API host buffered probada con transporte sintético. Gap de presencia de uso
demostrado por API pública (ausente/parcial/cero indistinguibles); resolver en R1.5
sin parsers privados. Retry429 exige `max_retries:0`, no basta `retry:false` en
opciones Req. Mint raíz1.10.0 tiene advisory CVE-2026-82672 corregido en1.10.1;
propuesta mínima documentada para seguimiento, no actualización a ciegas.
Revisión fresca de R1, streaming y aceptación externa permanecen abiertas.

**Follow-up posterior R1.1/R1.2:** autorización Mint recuperada; floor y lock a
Mint1.10.1, sólo esa dependencia actualizada. Focal TCP13 y consumidor nuevo9 pasan;
suite final adapter672/0/28 sin instrumentación. Dos rojos anteriores de readiness
100ms se conservan: diagnóstico75/84ms no cerró causa y no se amplió timeout.
Review R1.1 `task_aa5983de6b0e` recibida; no equivale a review final R1.4–R1.6.

### Verificación de la preparación del plan

Unidad documental del 2026-09-21, sin cambios en `lib/`, dependencias o versión:

- 57 subunidades únicas, 10 escenarios y 6 gates; referencias de IDs y C7 coherentes.
- 200 enlaces locales en 34 Markdown correctos, incluidos los archivos históricos movidos.
- Formato de `mix.exs`, ExDoc con warnings-as-errors y `git diff --check` correctos.
- Snippets existentes 7/7, seed 0, Elixir 1.20/OTP29 sobre BEAM existentes; comprobación
  documental, no una nueva aceptación runtime ni de las funciones planificadas.
- Preview local nominal 1.3.0 con 97 archivos: bytes coinciden con el checkout,
  documentos vigentes incluidos y prompts/archivo excluidos. No publicación.

Artefactos temporales: `/tmp/opencode/exagent-v2-plan-docs` y
`/tmp/opencode/exagent-v2-plan-preview.tar`. Comprobadores de esta unidad:
`/tmp/opencode/exagent-release-doc-check.py` y
`/tmp/opencode/exagent-v2-plan-check.py`. No son requisitos del consumidor.

### Replanteo documental verificado — 2026-09-22

Diseño8.22 y normas activas actualizados; síntesis durable de investigación con
permalinks/versiones en framework-direction§9, comparación previa delimitada como
histórica y relevo checkout-only `docs/prompts/continue-v2-reqllm.md` preparado.
La implementación autorizada se retoma en otra Task tras revisión fresca.
No se cambió runtime/tests/config/deps/lock/CI/guards ni nominal; C7 permanece.

- `python /tmp/opencode/exagent-v2-plan-check.py`: exit0, **57 IDs únicos**, A1–A10
  y G1–G6 conservados; referencias y alcance preparados coherentes.
- `python /tmp/opencode/exagent-release-doc-check.py`: exit0, **222 enlaces locales
  en40 Markdown**. Primer intento exit1 por ancla nueva Jido/ReqLLM; se corrigió
  el encabezado a Jido-ReqLLM, sin cambiar checker ni ocultar fallo.
- Con prefijo aislado de environment, `EXAGENT_OFFLINE=1 MIX_ENV=dev mix docs
  --no-compile --warnings-as-errors --output /tmp/opencode/exagent-stock-replan-docs`:
  exit0; generó HTML/Markdown/EPUB y anunció compilación incremental de1 archivo
  pese a `--no-compile`. Sin edición de fuentes runtime ni instalación de tooling.
- `git diff --check`: exit0. Prompts quedan fuera de extras ExDoc y se citan como
  paths checkout-only; no se cambió mix para indexarlos. No suite runtime repetida,
  nuevo TAR ni aceptación de proveedor/DB/backend por esta unidad documental.

Los criterios afectados quedan **reabiertos**, no verificados por prosa. El
baseline691/0/28 y SHAs/TAR previos siguen históricos; la próxima evidencia runtime
debe empezar por el gate del sobre R1.2, no R0/Jido de nuevo. Detalle de entrega
temporal en `/tmp/opencode/exagent-jido-reqllm-replan/DOCS-DELIVERY.md`; las decisiones,
fuentes y siguiente acción necesarias para retomar están en estos documentos.
