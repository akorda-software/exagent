# ExAgent — Principios y decisiones de diseño

La revisión de una continuación compara el nombre y los argumentos que el
host muestra con los valores del registro en la revisión vigente. En una
aplicación Phoenix, cambiar el paquete mostrado en una solicitud y conservar
su hash permitía aprobar el envío original. La comparación reutiliza la
lectura previa al autorizador y el CAS existente protege el intervalo hasta
la escritura. La aplicación puede presentar los argumentos con formato,
conservando la solicitud original en el servidor. Las decisiones con ID
lógico mantienen su contrato y los acuses antiguos se reintentan por su
identidad original.

> Referencia de principios y decisiones. Para el mapa vigente, empieza por
> [Arquitectura actual](overview.md); para prioridades, consulta la
> [hoja de ruta](../development/roadmap.md).
>
> Las secciones 3–7 conservan el contexto arquitectónico original. Sus etiquetas
> «NUEVO»/«futuro» y comparativas no describen el estado actual. Las decisiones
> posteriores de la sección 8, las guías y el [estado verificado](../status.md)
> prevalecen sobre esas descripciones históricas.
> La decisión **8.22 (2026-09-22)** sustituye los requisitos de fidelidad raw,
> presencia de uso y cota predecode como objetivos de ReqLLM en8.15–8.18.
> Conserva sus reproducciones y guards como estado runtime, no como aceptación
> del nuevo contrato. C7 y los contratos de autoridad/recuperación permanecen.

## Versiones de memoria que PostgreSQL no puede representar (2026-11-22)

El contrato de memoria admite enteros no negativos. Una llamada directa a
`Memory.Postgres.store/4` con una versión emitida por ETS llegó al encoder
de Postgrex, que lanzó `DBConnection.EncodeError` antes de comparar la fila.
Tras la revisión, el adaptador valida su configuración y devuelve
`{:error, :conflict}` si el entero supera el máximo de `bigint`. Para ese
token no se serializa el contenido ni se consulta el Repo. Hacer la
comparación en SQL también requeriría enviar el dato que se puede descartar.
Los consumidores directos pueden usar su manejo habitual de conflictos
y volver a leer el destino. Las pruebas comprueban reemplazo y borrado,
con la fila presente y ausente, y el paso del máximo representable al Repo.

## Creación exclusiva de archivos de memoria (2026-11-22)

Dos agentes podían ver ausente el mismo archivo y crearlo sucesivamente.
La segunda escritura reemplazaba la primera, incluso al usar dos grafías
Unicode equivalentes. La revisión situó la decisión en la configuración
de la herramienta. Un parámetro por llamada permitiría al modelo omitir
la condición y cambiaría el esquema de las herramientas ya configuradas.
Con `overwrite_on_create: false`, cada intento de escritura comprueba el
nombre normalizado en el árbol recién leído. Si el archivo existe, devuelve
un error corregible antes de escribir. El host sigue pudiendo editarlo
con los comandos habituales.

La configuración predeterminada conserva su definición. En modo exclusivo
el esquema describe la restricción incluso si la aplicación personaliza la
descripción general. Cambiar la opción altera la huella de una herramienta
de escritura para las continuaciones persistidas. La regresión fuerza un
conflicto entre lectura y escritura y comprueba el contenido del ganador.

## Listar snapshots sin namespace en PostgreSQL (2026-11-22)

En una tabla con un snapshot visible y 32 de otro espacio, el listado
público recibía 33 filas del Repo. Filtrar las claves en Elixir antes de
decodificar seguiría transfiriendo el contenido ajeno. Tras la revisión,
la consulta excluye el prefijo físico reservado con una comparación
literal bajo la colación `C`. Se aceptan el ID vacío, los IDs cortos y los
que sólo se parecen al prefijo. Se sigue validando el ID dentro de cada
snapshot. El callback físico del adaptador continúa disponible para los
consumidores que lo delegan.

En PostgreSQL 17.4, el Repo devolvió una fila y 623 bytes del campo
`data` frente a 1.046.109 bytes en la consulta anterior. Esta medición
cuenta el contenido devuelto por la consulta. Las lecturas de disco y el
plan dependen de la instalación. La tabla existente sirve sin migración.

## Listar snapshots de agente por namespace en ETS (2026-11-22)

Al pedir un solo snapshot, la ruta genérica leía y decodificaba también
los de otros espacios. Una fila ajena con un valor que no era iodata
llegaba a interrumpir el listado con `ArgumentError`. Tras la revisión,
ETS selecciona las claves físicas de agente con el prefijo del namespace.
La comprobación canónica de la clave y la lectura validada conservan la
identidad lógica del snapshot. Un borrado entre selección y lectura
permite que la fila desaparezca del resultado.

Un recorrido por rango aprovecharía una tabla ordenada, pero exigiría
otra implementación para tablas sin orden. La selección funciona con los
cuatro tipos de tabla ETS y puede recorrer claves ajenas. Con una fila
visible y 256 ajenas, la traza de `Storage.snapshot/3` pasó de 258 llamadas
a una. La interfaz y el formato almacenado conservan sus contratos.

La consulta pública sin namespace también decodificaba datos que
descartaba. El wrapper de Store pide ahora a ETS sólo los pares de clave
y contenido cuyo ID carece del prefijo reservado. Seleccionar el par
completo conserva cada objeto visible de tablas `bag` y `duplicate_bag`.
El filtro incluye el ID vacío y los IDs más cortos que el prefijo.
El callback físico de ETS sigue devolviendo también snapshots con clave
reservada para los adaptadores que delegan en él. Una fila visible con
contenido que no sea iodata conserva el `ArgumentError` anterior.

## Consultar trabajos por estado y límite (2026-11-22)

Con 256 trabajos terminados y uno activo, `Jobs.list/1` devolvía 257 filas
que referenciaban 15.360.660 bytes de resultados para mostrar un solo
trabajo activo. La VM local comparte los binarios grandes por referencia.
Tras la revisión, `Jobs.list/2` filtra por estado en el almacén local,
ordena los trabajos coincidentes por fecha de inicio y aplica el límite.
La consulta de la sonda devolvió una fila con cero bytes de resultado.
Se mantiene el conjunto visible de trabajos activos y terminados retenidos.
El mismo recorrido sirve para cada estado sin mantener otro índice.

Los almacenes remotos anteriores sólo reconocen el mensaje `:list`.
Mientras se admitan esos nodos, el cliente usa ese mensaje y filtra
la respuesta localmente. La optimización remota podrá usar el mensaje
nuevo cuando la versión mínima del protocolo distribuido lo garantice.
La sonda con el servidor de Jobs de v2.3.0 comprobó la consulta por PID
y por nombre registrado y verificó que el trabajo siguió activo.

## Cobertura de peticiones en Eval (2026-11-22)

Un intento con cero peticiones y otro fallido sin contador daban el mismo
`summary.requests` de cero. Tras revisión se añade `request_coverage`
al resumen. Recorrer los resultados en cada consumidor de CI duplicaría la
regla para incluir los fallos con contador y tratar la suite vacía.
El subtotal conserva su significado. Los consumidores que lean resúmenes
anteriores pueden comprobar la presencia de la clave. La cobertura describe
los contadores entregados al host, incluidos los ceros que Composition
suministra por defecto cuando falta el contador del nodo. El tráfico HTTP
real requiere instrumentación del transporte.

Los resultados de Eval ya guardaban las llamadas a herramientas por
intento. Un agente que reservó una llamada, un fallo con dos en su
resultado parcial y un fallo sin contador dejaron `[1, 2, nil]`. El
resumen omitía el dato y cada consumidor de CI debía agregarlo.
Tras la revisión se añaden `tool_calls` y `tool_call_coverage` al resumen.
El ejemplo da tres con cobertura parcial. Se filtran los enteros no
negativos antes de sumar y medir la cobertura del contador para que los
valores malformados de resultados antiguos tampoco contribuyan. La
regresión con permiso denegado cuenta la reserva y comprueba que la
función de la herramienta nunca se ejecutó. Los resúmenes guardados
anteriormente pueden leerse con `Map.get/2`.

## Coste de leer el objeto JSON de un snapshot (2026-11-22)

En una conversación con un historial de 656 kB, identificar el tipo de
registro costaba por sí solo unos 0,95 ms en ETS. El lector volvía a
decodificar los mismos bytes para cargar el snapshot. Ahora comprueba la
presencia de la clave raíz `record_version` y entrega ese mismo mapa al
códec de agente o sesión. Después valida el ID y los campos normalizados.
El mismo lector comprueba el candidato antes de guardarlo. El control de la
fila existente sigue bajo el bloqueo ETS o la condición de escritura SQL.

En Jido, el checkpoint puede referenciar el hilo por ID y revisión. Adoptar
un historial separado requeriría coordinar dos escrituras y migrar registros.
Para este coste medido basta reutilizar el objeto decodificado dentro de la
llamada. [Persistencia de Jido](https://jido.hexdocs.pm/Jido.Persist.html)

## Validación antes de sustituir un checkpoint (2026-11-22)

ETS confirmó una pausa con una versión de política cero. La sesión creyó
guardada la revisión 2, aunque el reinicio falló y la revisión 1 ya se había
sustituido. El adaptador Postgres también enviaba al Repo historiales que su
propio lector rechazaba. Para snapshots ordinarios, ambos adaptadores validan
los bytes candidatos con el lector y escriben esos mismos bytes. El control
ocurre antes de tomar el bloqueo ETS o de ejecutar el SQL condicional. Un
candidato inválido falla primero incluso si la clave contiene un registro
atómico. Continúa siendo el backend quien decide si admite la sustitución.

Validar únicamente en la sesión dejaría sin protección las llamadas directas
al Store y las fechas que, tras normalizarse a UTC, exceden el intervalo
serializable. Verificar después de escribir ya habría perdido la revisión
anterior. Al crear el checkpoint también se exige la versión positiva que
declara el callback de la política, incluso con un Store propio. Su estado
puede ser cualquier valor JSON que su códec sepa restaurar. La validación
de bytes no ejecuta la restauración de la política del host. Cada Store
personalizado sigue siendo responsable de su codificación y de su acuse.

## Lectura del historial en un registro de continuación (2026-11-22)

Al leer un registro de agente, el códec ya había comprobado el JSON del
historial. La validación posterior de la forma normalizada volvía a codificar
y recorrer los mismos mensajes. Una lectura de `Continuation.get/2` con ETS
y 300 mensajes de prueba decodificaba el historial cuatro veces entre la
validación del backend y la del Store.

Tras revisión independiente, `Record.snapshot/2` conserva los bytes del
historial que acaba de validar. En la segunda pasada del códec comprueba la
forma normalizada de los demás campos y el ID, y devuelve el historial
original junto con esos campos. Así se conservan el orden de los errores y
la lectura de versiones anteriores. Un snapshot entregado directamente por
un Store personalizado todavía necesita validar su historial completo.

Eliminar por completo la segunda pasada aceptaría fechas que el desplazamiento
horario lleva fuera del intervalo serializable en UTC. En sesiones antiguas
también podría aceptar una versión de política inválida al migrar de v1 a v2.
La ruta de sesión mantiene su comprobación completa. La optimización aprovecha
el binario presente en cada registro, sin caché entre revisiones. En Jido,
la rehidratación del agente carga el hilo asociado a su checkpoint y comprueba
la revisión indicada por el puntero.
[Persistencia en Jido](https://jido.hexdocs.pm/Jido.Persist.html)

## Límites de uso de pasos y delegados (2026-11-22)

Con `request_limit: -1` en B, A ejecutó una herramienta antes de que la
intersección con los límites persistidos terminara el Writer y al proceso
llamante. La secuencia quedó reclamada en la revisión 17. Un router que
eligió A aceptó la misma definición. Un delegado con `usage_limits: false`
llegó a ejecutar su herramienta porque el valor se interpretó como ausente.

Tras revisión independiente, la admisión común valida cada política declarada
con las opciones de ámbito del paso. El cargador de un delegado valida la
política en cuanto conoce el agente, también durante la restauración. El
Writer comprueba el límite de la hoja antes de combinarlo con el del padre,
incluso cuando se solicita la incorporación de un paso directamente. Así se
conserva la intersección que usan las ejecuciones válidas. Esperar al primer
despacho dejaría los efectos de pasos previos y la caída del Writer seguiría
siendo posible durante la preparación.

La política puede ser `nil` o un struct completo de `UsageLimits`. El host
recibe el error del campo inválido, o `:invalid_usage_limits` si la forma es
incorrecta, y puede corregir la configuración. Un límite válido de cero se
aplica durante la admisión de la petición. Para un delegado dinámico, los
efectos confirmados antes de que el cargador devuelva su agente siguen en el
registro. Los registros anteriores mantienen sus revisiones y sus reglas de
recuperación.

Jido Action comprueba los contratos de los componentes antes de ejecutar un
Flow. Pydantic AI muestra cómo compartir el uso entre un agente y su delegado
para aplicar límites al conjunto. En ExAgent la comprobación del dato estático
precede a la reserva de capacidad en el ámbito compartido.
[Validación en Jido Action](https://jido-action.hexdocs.pm/3.0.0-beta.12/debugging-flows.html#validate-before-execution)
· [Delegación en Pydantic AI](https://pydantic.dev/docs/ai/guides/multi-agent-applications/)

## Evidencia de un paso para revisar la respuesta final (2026-11-22)

En una secuencia y en un router, la consulta dejó un recibo en el historial
del paso. El juez determinista rechazó la respuesta final cuando recibió
el historial vacío de la raíz y la aceptó al recibir el recibo. Se observó
el mismo resultado al releer ambas ejecuciones completadas.

Tras revisión independiente, `Eval.judge/1` acepta el selector `:step` que
ya usa `Eval.tool_called/2`. La selección pertenece a cada criterio. Cambiar
los mensajes en el target alteraría la evidencia de los demás criterios.
Combinar todos los historiales añadiría contenido de otras ramas y competiría
por el espacio reservado al recibo. El juez conserva la tarea, la referencia
del caso y la respuesta global. La etiqueta de la transcripción indica
cuándo procede de un único paso. El renderizador conserva las marcas de
omisión y el límite en bytes. La búsqueda se limita a los pasos directos.

Jido.Runic documenta cómo rastrear el origen de un hecho. El ejemplo de
LangSmith para evaluar una respuesta recupera los documentos de un paso
intermedio y los compara con la salida de la raíz. Aquí se usa el historial
ya retenido en el resultado público, también tras reanudar el workflow.
[Procedencia en Jido.Runic](https://jido-runic.hexdocs.pm/Jido.Runic.Introspection.html#provenance_chain/2)
· [Evaluación de pasos intermedios en LangSmith](https://docs.langchain.com/langsmith/evaluate-on-intermediate-steps)

## Validación de la retención por paso (2026-11-22)

Con un límite de cero bytes en el paso B, la secuencia hizo dos peticiones
y ejecutó una herramienta en A antes de devolver `:invalid_retention_limits`.
Un router con la misma configuración llegó a completar la rama A. Ambos
límites eran conocidos al recibir la definición y las opciones del run.

Composition y Flow validan los límites efectivos de cada paso directo en la
admisión compartida de `run/3` y `resume/3`. Validar solo las opciones
explícitas dejaría pasar un valor inválido del agente. Comprobar el agente
al construir la definición impediría corregir ese valor al ejecutar el paso.
Se conserva la precedencia por clave y el rango de `Retention.limit?/1`.
Esto incluye ramas sin seleccionar y lecturas de registros completados.
Al corregir el valor, el host puede reutilizar la referencia vigente.
Los tamaños de los datos y las delegaciones dinámicas se comprueban durante
la ejecución. Al restaurar un paso activo sigue aplicándose el mínimo entre
el límite actual válido y el persistido.

Jido Action comprueba los contratos de las acciones antes de ejecutar un Flow.
Step Functions permite validar la sintaxis de una definición antes de crear el
recurso. En ExAgent la admisión ya recibe tanto la definición como los límites
que el host puede sustituir en esa llamada.
[Validación de Flows en Jido Action](https://jido-action.hexdocs.pm/3.0.0-beta.12/debugging-flows.html#validate-before-execution)
· [Validación de definiciones en Step Functions](https://docs.aws.amazon.com/step-functions/latest/apireference/API_ValidateStateMachineDefinition.html)

## Diagnóstico de selección y mezcla en Flow (2026-11-22)

Un router devolvió un ID de rama desconocido antes de la primera petición.
Su registro atribuyó el fallo a un lote de herramientas. Lo mismo ocurrió
al lanzar una excepción en la mezcla o producir una salida que excedía el
límite. El frame ya conservaba la fase del fallo de host, pero el resultado
público dejaba vacío `error_phase`.

Tras revisión independiente, Flow proyecta la fase desde el `host_error`
confirmado. Un cursor de selección o mezcla en curso solo prueba la
admisión del callback. Las nuevas escrituras usan textos fijos para el
ID inválido, el fallo del selector, el fallo de la mezcla, el resultado no
representable y el exceso de tamaño. Los códigos y el marcador de omisión
conservan su forma anterior. Así se aprovecha el lector existente y se
evita incorporar argumentos, salidas o excepciones al registro. El primer
fallo de selección sigue ofreciendo su causa local al llamante. Al releer
un registro antiguo se conserva su mensaje y se recupera su fase.

Jido Action incluye la fase entre los datos de diagnóstico de un Flow.
Step Functions documenta el error y la causa en su evento de fallo terminal.
[Diagnóstico de Flows en Jido Action](https://jido-action.hexdocs.pm/3.0.0-beta.12/debugging-flows.html)
· [Evento de fallo en Step Functions](https://docs.aws.amazon.com/step-functions/latest/apireference/API_ExecutionFailedEventDetails.html)

## Criterios de uso de herramientas por paso (2026-11-22)

En una secuencia y un Flow paralelo, A y B ejecutaron la misma herramienta
con el mismo identificador de llamada y argumentos distintos. El criterio
de ausencia aplicado a la raíz aprobó porque su historial estaba vacío.
Cada paso conservaba la petición y su recibo. Un adaptador en el target
podía exponer uno de esos historiales. Para puntuar ambos en la misma
ejecución hacía falta repetir la selección dentro de cada evaluador.

Tras revisión independiente, `Eval.tool_called/2` permite seleccionar el
ID declarado en cada criterio. Busca una única coincidencia y aplica al
historial elegido las reglas de argumentos, correlación de respuestas y
omisiones que ya usa para la raíz. Concatenar historiales perdería la
atribución de las llamadas a su paso. La lectura terminal evalúa las
llamadas conservadas desde el inicio de ese paso. El registro de efectos
de la aplicación sigue siendo la evidencia de una escritura externa.

Jido.Runic ofrece informes del historial de pasos y LangSmith documenta
la evaluación de pasos intermedios a partir de las ejecuciones hijas.
[Jido.Runic.Introspection](https://jido-runic.hexdocs.pm/Jido.Runic.Introspection.html#step_report/1)
· [Evaluación de pasos intermedios](https://docs.langchain.com/langsmith/evaluate-on-intermediate-steps)

## Precio y tokens al completar un workflow (2026-11-22)

Dos peticiones con un precio comunicado de dos céntimos cada una
produjeron tres tokens de entrada y al menos dos de salida. La primera
petición omitió los tokens de salida. El registro de la secuencia guardó
el precio total de cuatro céntimos, pero la proyección aplicó otra vez
`Usage.partial/1` a toda la ejecución. El precio pasó a desconocido y se
perdió la cobertura completa de entrada. Un Flow produjo el mismo resultado.

Tras revisión independiente, una ejecución confirmada como completada
con todos sus resultados disponibles usa la suma de las vistas de cada
operación para el ancestro raíz en el scope de versión 2. Al persistir
esas vistas, el scope ya califica el precio y cada dimensión de tokens,
también para los intentos interrumpidos. Volver a interpretar el informe
terminal de cada modelo duplicaría ese cálculo y dejaría fuera las
tarifas específicas del ancestro. La marca de contabilidad de herramienta
rechazada sigue degradando la ejecución completa. Para estados abiertos,
fallidos y registros sin las vistas por ancestro se mantiene la proyección
conservadora.

Eval conserva esas dimensiones cuando recibe un workflow completado.
La lectura terminal de un registro anterior aplica el mismo cálculo, sin
retasar las operaciones. LangSmith también permite registrar un precio
directamente en una ejecución con independencia de las tarifas por token.
[Contabilidad de costes de LangSmith](https://docs.langchain.com/langsmith/cost-tracking)

## Estado de un workflow en Eval (2026-11-22)

Una función puede entregar a Eval el resultado de una secuencia o de un
Flow. Ambos devolvían `:completed` al terminar, pero Eval guardaba `nil`
junto a la salida y las peticiones. Como consecuencia, una comprobación
de CI que exigía el estado terminal rechazaba las dos ejecuciones.

Tras revisión independiente, Eval reconoce `:completed` como estado de
ExAgent. Conservar el valor comunicado permite cotejar el informe con el
resultado original. Traducirlo a `:succeeded` perdería esa distinción.
La calificación corresponde a los evaluadores. Un informe anterior que
solo conservó `nil` carece de evidencia para reconstruir ese estado.
Jido.Runic también documenta la pausa y el final de su estrategia de
workflow como resultados observables. [Ciclo de vida de Jido.Runic](https://jido-runic.hexdocs.pm/Jido.Runic.Strategy.html#module-status-lifecycle)

## Memoria de la confirmación de una rama de Flow (2026-11-22)

El coordinador de Flow obtiene del registro confirmado las salidas que
entrega a la función de mezcla. Al terminar una rama también recibía el
resultado completo del agente, incluidos el modelo y el historial. En
una prueba con cuatro ramas, cada una con 100.000 pares de enteros en su
modelo y una salida de un carácter, poner en cola las cuatro respuestas
y sus avisos de terminación añadió 16.016.672 bytes al proceso llamante.
La sonda detuvo el llamante durante el envío y midió su memoria con
`Process.info/2` y el buzón configurado como `:off_heap`.

Tras revisión independiente, la rama envía una confirmación de tamaño
fijo al recibir el acuse del Writer. Los errores llevan su causa para que
el coordinador pueda comunicar una continuación incierta. Usar solo la
notificación del monitor perdería esa causa. Con el cambio, las mismas
cuatro respuestas y avisos añadieron 864 bytes. La medición cubre la
espera de esos mensajes, no el consumo total de una ejecución.

En Jido, `Exec.await/2` entrega el resultado de la acción directamente a
su consumidor. En Flow, el consumidor de la salida es la función de mezcla
y ya dispone de la copia persistida. La guía de eficiencia de Erlang explica
el coste de copiar términos entre procesos y las excepciones para literales
y binarios compartidos. [Jido.Exec.await/2](https://jido-action.hexdocs.pm/Jido.Exec.html#await/2)
· [Envío de mensajes en Erlang](https://www.erlang.org/doc/system/eff_guide_processes.html#sending-messages)

## Respuestas de ramas en el buzón del llamante (2026-11-22)

Una aplicación esperaba el resultado de un trabajo independiente mientras
ejecutaba un Flow. El coordinador consumió ese mensaje porque coincidía
con el formato de una respuesta de rama. Después de completar las ramas,
el llamante aún tenía el `:DOWN` del otro trabajo, pero había perdido su
resultado. El mismo caso se reprodujo al reanudar un router.

Tras revisión independiente, cada rama incluye el PID del Writer en su
respuesta. El Writer se crea para cada intento y el coordinador ya dispone
de ese PID al entrar en el `receive`. Una referencia adicional habría
requerido pasarla por toda la recursión. El monitor de cada rama sigue
confirmando su terminación. Los mensajes pendientes de un intento abandonado
quedan en el buzón de su dueño. Jido.Exec también espera una acción
asíncrona por referencia, y Task documenta la correlación entre el
resultado y su monitor. [Jido.Exec.await/2](https://jido-action.hexdocs.pm/Jido.Exec.html#await/2)
· [Mensajes de Task](https://elixir.hexdocs.pm/Task.html#await/2-compatibility-with-otp-behaviours)

## Validación del tipo de coordinación antes de usar el Store (2026-11-22)

Al entregar un router válido al ejecutor de secuencias, la comprobación de
identidad aceptaba el Flow. El Writer creaba el registro y reclamaba el ID.
Solo después se rechazaba el primer paso con `:flow_branch_unavailable`.
La llamada correcta a `Flow.run/3` con el mismo ID ya devolvía
`:continuation_pending`, aunque el selector y el modelo seguían sin ejecutar.

Tras revisión independiente, las dos entradas de ejecución de Composition
exigen una definición de secuencia. Las cláusulas de entrada permiten
devolver también un parcial de apertura sin pasos para el tipo equivocado.
El Writer y el validador de frames siguen usando la identidad portable
compartida. Redirigir un router automáticamente habría dado al host dos
formas de iniciar el mismo flujo. AWS Step Functions también distingue
entre una referencia válida y una referencia que admite su operación de
inicio. [StartExecution](https://docs.aws.amazon.com/step-functions/latest/apireference/API_StartExecution.html)

## Intentos con errores de evaluación en CI (2026-11-22)

Un informe con cinco intentos contenía un fallo del target, una respuesta
incorrecta, una excepción del evaluador y un plazo de evaluación vencido.
La cabecera mostraba un solo error. Sumar los contadores de los evaluadores
daba tres, porque el plazo invalidó las dos puntuaciones del mismo intento.
Dos intentos quedaron afectados por fallos de evaluación.

Tras revisión independiente, el resumen cuenta las filas con al menos una
puntuación marcada como error. La cabecera informa de los fallos del target
y de los intentos afectados por errores de evaluación. El motivo y la
puntuación por sí solos son ambiguos en informes antiguos. El cálculo
usa las marcas del informe y conserva el plazo conjunto de los evaluadores.
Pydantic Evals también distingue los fallos de ejecución de las excepciones
de sus evaluadores de informe. [Informes de Pydantic Evals](https://pydantic.dev/docs/ai/api/pydantic_evals/reporting/)

## Cobertura por dirección en un caso de Eval (2026-11-22)

Dos respuestas de un agente que terminó con éxito comunicaron 3 y 0 tokens
de entrada. Solo la segunda comunicó salida. El scope registró la entrada
completa y la salida parcial, pero Eval publicó ambas como parciales.
En el caso con un delegado ReqLLM, la diferencia se reprodujo también
al acumular el uso del hijo en el informe del padre.

La revisión independiente planteó el caso de una respuesta entera sin uso.
En pruebas públicas con dos y tres peticiones, tanto en streaming como en
modo normal, la lectura del scope al terminar ya recogía ese hueco. Por eso
el cambio se limita a la creación de la fila de Eval. Solo una ejecución
finalizada con éxito y con cobertura explícita distinta por dirección puede
conservar la etiqueta completa frente al estado global parcial. Ante una
interrupción o una indicación global sin ese detalle se conserva la lectura
anterior. Corregir la fila también corrige el resumen de la suite y los
consumidores de la API. Pydantic Evals también expone los resultados de los
casos y sus agregados por separado. [Informes de Pydantic Evals](https://pydantic.dev/docs/ai/api/pydantic_evals/reporting/)

## Claves de configuración de la tarifa plana (2026-11-22)

Un host configuró un céntimo por token en ambas direcciones y un tope de
nueve céntimos. Al escribir `output_per_1k_cent` en singular, solo se
tasaron los ocho tokens de entrada. La herramienta se ejecutó y hubo un
segundo POST. Con el nombre correcto, los dos tokens de salida elevaron el
precio a diez y el run se detuvo antes de la herramienta.

Tras la revisión independiente, el constructor valida las dos claves
admitidas. Exigir ambas habría impedido usar una tarifa parcial legítima.
Un host que recibe una fila de catálogo selecciona y convierte las tarifas
que necesita. GenAI Prices admite un contexto para seleccionar variantes
de un catálogo por modelo. En el estimador plano de ExAgent las cifras
proceden del mapa que entrega el host, de modo que una errata puede dejar
una dirección sin precio. [Contexto de precios de GenAI Prices](https://github.com/pydantic/genai-prices/blob/main/packages/python/README.md#request-pricing-context)

## Informes acumulados de una petición en streaming (2026-11-22)

Un adaptador comunicó 8/2 tokens y al cierre actualizó la salida a 40.
El scope conservó los ocho de entrada, pero les asignó la cobertura del
campo ausente. El estimador se quedó en diez céntimos y el run ejecutó una
herramienta con un presupuesto de veinte. Tras la revisión independiente,
el estimador recibe los ocho anteriores como parciales y los cuarenta
actualizados. El subtotal de 48 detiene la herramienta. Sumar ambos
informes habría contado dos veces los dos primeros tokens de salida.

Esta regla afecta a las actualizaciones de una misma petición. Un cero
explícito sustituye el contador anterior. Un precio del proveedor se sigue
leyendo aunque el informe solo traiga el precio, y restaurar el scope
conserva el subtotal que guardó. Jido AI usa las señales de uso para
actualizar sus cuotas y Pydantic AI expone el uso acumulado durante el stream.
[Cuotas de Jido AI](https://jido-ai.hexdocs.pm/retrieval_and_quota.html)
· [Uso durante el streaming en Pydantic AI](https://pydantic.dev/docs/ai/api/models/base/#pydantic_ai.models.StreamedResponse.usage)

## Contadores antiguos en una ejecución (2026-11-22)

Un modelo devolvió ocho tokens de entrada y dos de salida con cobertura
conocida, seguidos de 400 y 90 importados de un historial sin metadatos
de contabilidad. El resultado comunicó 408/92 con cobertura parcial. Con
un límite estimado de 50 tokens de entrada, el segundo resultado detuvo
la herramienta. El modo estricto la detuvo por falta de cobertura.

Tras la revisión independiente se aplazó cambiar esta suma. Excluir los
contadores antiguos permitiría ejecutar esa herramienta y alteraría el uso
acumulado al restaurar una conversación. En una composición guardada en ETS,
la validación compara el uso del hijo con la suma de sus operaciones.
Al cambiar solo la suma, un registro válido de revisión 16 pasó a devolver
`:invalid_record` en `Continuation.get/2`. Conservar una fórmula distinta
para el registro mantendría su lectura, pero dejaría dos totales para el
mismo hijo. La reconciliación de modelos también incluye el uso en el
contenido que identifica el recibo. Una revisión del formato tendrá que
preservar la repetición del recibo y comprobar la misma decisión de
presupuesto en ejecuciones continuas y reanudadas.

## Tokens conocidos en el resumen de una evaluación (2026-11-22)

Un caso medido comunicó ocho tokens de entrada y dos de salida. Un historial
anterior a los metadatos de contabilidad conservaba 400 y 90. Eval mostraba
ambas dimensiones del segundo caso como desconocidas, pero incluía sus
cifras en el subtotal conocido de la suite. El error afectaba también al
resumen que un host puede usar en CI.

Tras revisión independiente, cada dimensión suma las filas con cobertura
completa o parcial, incluidas las ejecuciones fallidas que sí comunicaron
uso. El valor original sigue disponible en cada fila. Corregir solo el
formato de consola habría dejado afectados los consumidores del resumen.
El informe trabaja con el uso recibido de cada ejecución. Si el productor
ya ha agregado varias mediciones en un subtotal, Eval carece del detalle
para descomponerlo. Pydantic Evals también conserva los resultados por caso
y genera un resumen aparte. [Informes de Pydantic Evals](https://pydantic.dev/docs/ai/api/pydantic_evals/reporting/)

## Cobertura de tokens al recalcular el coste (2026-11-22)

Después de un 503 sin informe y de una respuesta con ocho tokens de entrada
y dos de salida, el coste total del run quedó desconocido. La cobertura
parcial sobrevivió a la exportación e importación JSON. Sin embargo, al
aplicar ambas tarifas a ese uso, el host obtuvo nueve céntimos como total
y envió otro POST bajo un presupuesto estricto de diez.

Tras la revisión independiente, la tarifa plana usa los criterios de
cobertura de ExecutionScope. Una cifra parcial en cualquiera de las dos
direcciones hace parcial el precio. Si una cifra falta o está marcada como
no disponible, el precio queda desconocido. Para un informe recién creado
sin metadatos basta comprobar sus dos contadores. En una prueba de 100.000
cotizaciones, construir el mapa contable en cada llamada consumía más tiempo
que la propia aritmética. Los informes importados conservan sus marcas.

El chequeo de límites sigue aceptando precios completos que el host conoce
por otra vía. Cambiar ese chequeo habría confundido una tarifa por tokens
con un importe independiente. La distinción entre cuotas de tokens y coste
monetario también importa al comparar con Jido AI, cuyo plugin de cuota
actualiza sus contadores al recibir la señal `ai.usage`.
[Cuotas en Jido AI](https://jido-ai.hexdocs.pm/retrieval_and_quota.html)

## Comprobación de un presupuesto desde el host (2026-11-22)

Con ocho céntimos parciales y un límite estimado de nueve, el run admitía
la petición siguiente pero el chequeo directo del host devolvía un exceso
con `{:partial, 8.0}` como importe. La comparación aplicaba el orden de
términos de Erlang a una tupla y un número. Con `:unknown` ocurría lo
mismo. [Comparación de términos en Erlang](https://www.erlang.org/doc/system/expressions.html#term-comparisons)

Tras revisión independiente, la comprobación convierte una cotización válida
al importe que admite la política antes de comparar los límites. Así el host
puede usar el subtotal indicado por su estimador. En modo estricto un subtotal
deja el coste total desconocido. Una cifra negativa o una forma inválida
falla con `:invalid_cost_estimate`. Desempaquetar el coste según el modo en
cada consumidor habría duplicado la regla. La función comprueba una lectura
puntual de uso acumulado. La reserva concurrente sigue a cargo de ExecutionScope.

## Coste de tokens con tarifa parcial (2026-11-22)

Un agente recibió ocho tokens de entrada a un céntimo por token y dos de
salida sin tarifa. Con un presupuesto estimado de siete céntimos ejecutó la
herramienta y envió una segunda petición. El estimador había devuelto
`:unknown` para la primera. El precio total era desconocido, pero la entrada
ya bastaba para detener el run. GenAI Prices también desglosa el coste de
entrada y salida. Las tarifas de ExAgent las aporta el host.
[Cálculo de precios de GenAI Prices](https://github.com/pydantic/genai-prices/blob/main/packages/python/README.md)

Tras la revisión independiente, el estimador puede devolver
`{:partial, subtotal}`. Un número solo habría presentado la parte tasada
como un precio completo y habría satisfecho indebidamente el modo estricto.
La marca acompaña a cada estimación en memoria porque el padre y el hijo
pueden usar precios distintos. Al exportar se usa el formato existente de
coste parcial, con `cents` nulo y `subtotal_cents` numérico. Una tarifa
ausente es relevante si hubo tokens en esa dirección. Una tarifa explícita
de cero sí los cubre. La cobertura de los tokens se calcula por separado.

## Opciones al construir la política de respaldo (2026-11-22)

Con ReqLLM y un servidor HTTP local, concatenar `max_retries: 0` y
`max_retries: 2` produjo cuatro POST. Invertir el orden produjo dos.
El agente devolvió la misma respuesta y contó una petición en ambos casos.
Con dos entradas `models`, el orden también decidía a qué modelo se enviaba
el historial. El constructor usaba el último valor, mientras que un host
que consultara la lista con `Keyword.get/2` leería el primero.
[Claves duplicadas en Elixir](https://hexdocs.pm/elixir/Keyword.html#module-duplicate-keys-and-ordering)

Tras revisión independiente, el constructor comprueba las claves al enumerar
las opciones para `struct!/2`. Así conserva los mapas y streams de pares
válidos y detecta un campo desconocido en el punto en que lo recibe.
El mismo código interno comprueba las opciones de OutputLimit y RepeatGuard.
Para sobrescribir una política base el host puede usar `Keyword.merge/2`.
Dar precedencia implícita al primer o último valor dejaría ambiguo cuántos
intentos autorizó. El recuento y el backoff también son opciones de ejecución
en Jido Action. [Configuración de Jido Action](https://jido-action.hexdocs.pm/configuration.html)

## Espera del reintento con observadores síncronos (2026-11-22)

Un proveedor local devolvió 429 con `Retry-After: 1`. Con 1.850 ms de plazo
y un manejador de telemetría que tardó 1.100 ms, el segundo intento cabía al
regresar del manejador. Fallback sumaba otro segundo de espera y terminaba
con el 429 original. La semántica HTTP cuenta el intervalo desde la respuesta.
Jido Action también configura la espera entre intentos mediante un backoff.
[RFC 9110 §10.2.3](https://www.rfc-editor.org/rfc/rfc9110.html#section-10.2.3)
y [configuración de Jido Action](https://jido-action.hexdocs.pm/configuration.html).

Tras la revisión independiente, Fallback toma el tiempo monotónico al
programar el reintento, antes de construir los metadatos del evento. Cuando
vuelve el manejador, descuenta los milisegundos enteros transcurridos. Así
conserva el mínimo del proveedor y el campo `delay` del evento. Comprobar
solo si venció el plazo al volver del manejador todavía perdería el intento
que cabe en el tiempo restante. El manejador sigue ejecutándose en el proceso
que emite el evento y por sí solo puede consumir todo el plazo.

## Uso comunicado en un error de Fallback (2026-11-22)

Tras un 503 sin informe, el respaldo devolvió una respuesta incompleta con
tres tokens de entrada y dos de salida. El error de la API de modelos y la
respuesta pendiente del run presentaban esos tokens como toda la petición.
El agregado del run ya marcaba la petición fallida como parcial. Calificar
solo el agregado dejaba a los consumidores de la respuesta y al estimador
con información distinta sobre los intentos que cubría la muestra.

Fallback aplica la misma regla a las respuestas de éxito y a las que llegan
dentro de un error. Conserva los tokens y el subtotal medidos. La comprobación
de historial que descarta un candidato antes de enviarlo conserva la cobertura
del intento que sí se ejecutó. En grupos anidados basta aplicar la misma
operación en cada nivel porque marcar un uso parcial dos veces conserva su valor.
La distinción importa al acumular costes a partir de informes individuales.
Por ejemplo, la cuota de Jido AI acumula los tokens comunicados por `ai.usage`.
[Cuotas de Jido AI](https://jido-ai.hexdocs.pm/retrieval_and_quota.html)

## Compatibilidad del estado devuelto al reintentar (2026-11-22)

Un adaptador aceptó el historial con su cursor inicial y, tras un 503,
entregó un cursor actualizado. Fallback adoptaba ese cursor, pero seguía
usando la aceptación del primero. Con ReqLLM y HTTP local se observó el
segundo POST incluso cuando el nuevo cursor habría rechazado el historial.
Ahora la selección se repite para el estado comunicado por el adaptador.
Si la respuesta de error carece de estado, se conserva la aceptación previa.
Comprobarlo en cada reintento también habría repetido callbacks sin cambio
de candidato. Comparar structs completos añadiría trabajo para deducir una
decisión que el propio adaptador expresa mediante `RequestError.model`.

La notificación de reintento y la espera siguen precediendo a la comprobación.
Después se aplican las reglas existentes para incompatibilidad, error terminal
y plazo agotado. La selección depende del candidato y del historial. Pydantic
AI también deja que cada candidato determine el historial que puede enviar.
[Modelos de respaldo en Pydantic AI](https://pydantic.dev/docs/ai/api/models/fallback/)

## Excluir herramientas de los avisos o del límite de salida (2026-11-22)

Al exceptuar un sondeo mediante una lista de herramientas vigiladas,
una herramienta añadida después quedaba también fuera de RepeatGuard.
La receta para conservar el resultado estructurado de la búsqueda tenía
el mismo problema con OutputLimit. Ambas capacidades aceptan ahora
`tools: {:except, nombres}`. El nombre se comprueba en cada llamada.
Un segundo campo habría requerido resolver la precedencia entre filtros,
y recalcular la lista en el host dependía de detectar cada cambio de
inventario. Los filtros existentes conservan su significado. Antes de
volver a una versión anterior, el host puede reconstruir las capacidades
con una lista explícita. Las pruebas verifican avisos tras recargar el
historial, contenido estructurado y qué resultado llega a `:on_truncate`.

## Opciones de detección de llamadas repetidas (2026-11-22)

Un agente que atendía el aviso de repetición ejecutó dos consultas cuando
el último `warn_at` valía 2. Con los mismos pares en orden inverso ejecutó
cuatro y terminó sin aviso. Repetir `tools` también cambiaba qué consultas
se vigilaban. El constructor exige una sola aparición de cada campo. El
host puede expresar su precedencia con `Keyword.merge(defaults, overrides)`.
El guard configurado y el historial conservan su forma.

RepeatGuard y OutputLimit usan la misma comprobación al enumerar los pares
que recibe `struct!/2`. Validar primero una copia completa de las opciones
habría consumido también la cola de un stream después de una clave
desconocida. [Claves repetidas en Elixir](https://hexdocs.pm/elixir/Keyword.html#module-duplicate-keys-and-ordering)

## Tamaño de resultados estructurados en OutputLimit (2026-11-22)

Para decidir si había que abreviar un mapa, el hook construía el binario
JSON completo aunque después devolviera el término original. Jason permite
pedir la misma codificación como iodata. El hook mide sus bytes y sólo
construye el binario si necesita preparar una vista abreviada. El encoder
se invoca una vez en ambos casos. Recortar directamente los fragmentos
también evitaría esa copia en resultados grandes, pero exigiría mantener
los cortes UTF-8 y las tres políticas de vista previa en otra representación.
[Codificación a iodata en Jason](https://hexdocs.pm/jason/Jason.html#encode_to_iodata/2)

Cuando hay recorte se recorre la iodata para medirla antes de copiarla.
En el ensayo local de 1.000 filas ese camino tardó entre 290 y 298 µs,
frente a 271–275 µs antes. El ahorro de memoria medido corresponde al
hook. La validación del resultado y la serialización del historial tienen
sus propias asignaciones.

## Validación de casos antes de ejecutar una suite (2026-11-22)

Una suite de dos casos con dos intentos por caso completaba las cuatro
peticiones aunque el segundo nombre fuera una tupla. Al mostrar un fallo
de ese caso, `Report.format/1` lanzaba una excepción. Con un target de
función, las opciones con claves de texto podían llegar al callback y unas
opciones de tipo mapa dejaban dos errores de tarea después de ejecutar el
primer caso. Corregir el formateador habría dejado esas peticiones y errores
en el informe.

La suite comprueba los campos de cada caso con las reglas del constructor
antes de iniciar tareas. Si falla el nombre, el diagnóstico indica la
posición del caso. Un target de función sigue decidiendo qué entradas acepta
y qué significan sus opciones. Pydantic Evals también usa el nombre del caso
para identificarlo en el informe y deja que el target defina el tipo de su
entrada. [Case en Pydantic Evals](https://pydantic.dev/docs/ai/api/pydantic_evals/dataset/#case)

## Comparación de texto sin distinguir mayúsculas en Eval (2026-11-22)

Con la referencia «Straße», cambiar la respuesta a «STRASSE» hacía que
`Report.compare/2` anunciara una caída de 1 a 0 en los dos evaluadores
configurados para ignorar mayúsculas. La conversión a minúsculas tampoco
equiparaba las sigmas griegas σ y ς. Ambos criterios usan ahora el plegado
Unicode de OTP. La búsqueda de términos conserva las referencias originales
para explicar qué falta. Para un criterio que recibe bytes ajenos a UTF-8 se
conserva la conversión anterior en todos sus operandos. Así un término
válido sigue siendo localizable en una respuesta con un byte inválido.
[Comparación de cadenas en OTP](https://www.erlang.org/doc/apps/stdlib/string.html#casefold/1)

El plegado usa las reglas independientes de idioma. La normalización de
acentos y la comparación específica de un idioma siguen siendo políticas
del evaluador del host. Pydantic Evals también permite elegir la sensibilidad
a mayúsculas en búsquedas textuales. [Contains en Pydantic Evals](https://pydantic.dev/docs/ai/api/pydantic_evals/evaluators/#contains)

## Omisiones de respuesta en la transcripción (2026-11-22)

Al importar un diagnóstico real, el revisor recibió el mismo texto vacío
para una respuesta omitida por tamaño y para un historial vacío. La
transcripción de Eval, Judge y Advisor ahora dedica una entrada al aviso
en el turno correspondiente. Rechazar la revisión entera habría descartado
también el contexto que el revisor todavía puede usar. El aviso comparte el
presupuesto de texto y puede quedar en un tramo abreviado. Una omisión
limitada al uso conserva el texto y las llamadas del modelo.

Jido también construye los mensajes que verá el modelo a partir del
historial. Aquí la información necesaria ya está en el marcador guardado
por ExAgent, por lo que basta con interpretarlo al preparar la transcripción.
[Jido.AI.Context](https://jido-ai.hexdocs.pm/Jido.AI.Context.html)

## Recuento de herramientas con respuestas omitidas (2026-11-22)

Un modelo pidió una herramienta con argumentos que excedían el límite de
retención. Al importar la respuesta de diagnóstico, `Eval.tool_called/2`
aprobaba `times: 0` porque la lista de partes estaba vacía. El marcador
se conserva durante la exportación e importación JSON. Cuando indica una
omisión de partes de respuesta, el número de coincidencias observables es
una cota inferior. Descartar todo el historial también habría descartado
una llamada visible que sí demuestra presencia o exceso. Si la cota deja
abierta la respuesta, Eval registra un error de calificación.

La omisión de detalles de uso puede marcar la propia respuesta y dejar sus
partes intactas. También puede faltar el contenido de un retorno que conserva
su identificador y estado. Ambos siguen aportando evidencia al criterio.
LangSmith describe un uso similar de evaluadores deterministas al comprobar
llamadas esperadas en una traza. [Tipos de evaluación en LangSmith](https://docs.langchain.com/langsmith/evaluation-types)

## Identidad de los intentos de Eval con aprobación (2026-11-22)

La receta original guardaba el ID en la explicación de un evaluador. Una
sonda con un segundo evaluador que termina con `:kill` perdió ambas notas
mientras la fila conservaba la pausa. Tras revisión se guarda en la fila
el ID lógico de una pausa devuelta con éxito. Así el host puede consultar
el registro aunque falle la puntuación o evalúe sin criterios. Un receptor
externo por intento habría requerido coordinar otro proceso. Los informes
nuevos pueden contener ese identificador incluso sin notas. Los consumidores
de informes anteriores pueden usar `Map.get(row, :continuation_id)`.

Tres repeticiones con una clave de continuación compartida produjeron una
pausa y dos conflictos. En cambio, tres ejecuciones de texto que terminaron
en serie usaron la misma clave y cada una recibió un único prompt de usuario.
Prohibir `repeat` con continuaciones también impediría ese uso. Asignar
claves implícitamente en Eval cambiaría dónde busca los registros el host.
La guía usa un target de función para elegir una clave exclusiva por intento.
La fila la vincula al caso y a su número de repetición. El host
lee del Store la petición de aprobación que puede autorizar.

Pydantic Evals también relaciona cada repetición con el nombre del caso de
origen. En ExAgent, ese nombre y el número de intento identifican la muestra
del informe. El host elige la clave de la continuación.
[Repeticiones en Pydantic Evals](https://github.com/pydantic/pydantic-ai/blob/main/pydantic_evals/pydantic_evals/dataset.py)

## Configuración del evaluador antes de ejecutar la suite (2026-11-22)

Con el mismo modelo y el mismo criterio que siempre devolvía `false`, un
umbral de `-1` en un struct actualizado elevaba la tasa de aprobados de
0 a 1 y aparecía como mejora en `Report.compare/2`. Un nombre en forma de
tupla impedía formatear el informe tras ejecutar el modelo. Eval comprueba
ahora los campos con el mismo predicado que el constructor. Esperar a
puntuar para detectar la configuración seguiría consumiendo peticiones.
Los errores de un callback válido continúan visibles en el informe.

Pydantic Evals también define el evaluador como una función que recibe un
contexto y conserva el fallo al puntuar como un resultado del evaluador.
ExAgent aplica el umbral al valor numérico de la calificación.
[Interfaz del evaluador en Pydantic Evals](https://github.com/pydantic/pydantic-ai/blob/main/pydantic_evals/pydantic_evals/evaluators/evaluator.py)

## Validación previa de opciones por caso en Eval (2026-11-22)

Una suite con dos casos y dos repeticiones dio un 50 % de aprobados y dos
errores por una clave mal escrita en el segundo caso. El modelo recibió dos
peticiones por el primer caso. Para un objetivo `%ExAgent{}`, Eval puede
detectar ese defecto antes de abrir el supervisor. Aplica la validación del
run a las opciones efectivas de cada caso y conserva las opciones originales
en los datos que recibe el evaluador. Validar los defaults por separado
rechazaría un historial que el caso reemplaza por uno válido.

El coste adicional es una comprobación estructural por caso, incluida una
lectura de su historial, independientemente de las repeticiones. Las
funciones de dos argumentos pueden definir sus propias opciones. Los fallos
del modelo y los plazos siguen contando por intento. Pydantic Evals también
valida la configuración del conjunto antes de ejecutar las tareas, por
ejemplo al comprobar los nombres de caso. [Construcción de Dataset](https://github.com/pydantic/pydantic-ai/blob/main/pydantic_evals/pydantic_evals/dataset.py)

## Opciones del agente en segundo plano antes del alta (2026-11-22)

Con una clave desconocida, una clave duplicada o un historial mal formado,
el padre persistía `"running"` y completaba su turno. La primera operación
del hijo rechazaba esas opciones y dejaba un trabajo fallido con cero
peticiones al modelo. Jobs comparte la validación estructural de
`ExAgent.run/3` para conservar un solo catálogo de opciones. La lista
estática se comprueba al construir la herramienta y el valor devuelto por
la función del host se comprueba antes del alta. El hijo sigue aplicando
sus límites al ejecutarse. Validar de nuevo un historial en el hijo cuesta
una pasada adicional sobre los mensajes y sus partes.

El rescate de `ArgumentError` se limita a la validación del valor devuelto.
En la sonda, el callback registró un efecto propio antes de fallar. El
estado incierto de esa ejecución permite al host reconciliarlo aunque Jobs
esté vacío. Oban también distingue el alta aceptada del rechazo de los
datos de un trabajo. [Contrato de Oban.insert/3](https://oban.hexdocs.pm/Oban.html#insert/3)

## Firma de la herramienta que se envía a Jobs (2026-11-22)

`Jobs.background/2` instala un callback propio de dos argumentos. El
preflight del modelo solo ve ese callback. Una herramienta con
`takes_ctx: :inherit` y una función de un argumento llegó a ejecutarse en
segundo plano aunque la ejecución directa la rechazaba antes de la primera
petición al modelo. La construcción del wrapper comprueba ahora la firma
original con el mismo predicado que el core. Comprobar todos los controles
de ejecución en ese punto también reevaluaría el plazo original cuando el
host ya ha elegido un plazo específico para el trabajo.

En Jido, la ejecución directa y la asíncrona reciben un módulo con el
callback `run/2`. ExAgent admite dos firmas para herramientas locales
según necesiten contexto. [Jido.Action](https://jido-action.hexdocs.pm/Jido.Action.html#c:run/2)
y [Jido.Exec](https://jido-action.hexdocs.pm/Jido.Exec.html#run_async/4).

## Resultado de Jobs cuando falla el codificador (2026-11-22)

Un trabajo devolvió un recibo con éxito. Al convertirlo a texto, un
`throw` o `exit` del codificador hacía que tanto `job_status` como el aviso
al Server presentaran el trabajo como fallido. Jobs usa la representación
`inspect` acotada que ya empleaba ante una excepción de codificación.
Crear un estado de error de formato habría dado estados distintos al
mismo recibo según cómo interrumpiese la conversión el codificador.
Los fallos en la función de trabajo siguen determinando su resultado.
El plazo cubre también la conversión y la preparación del texto alternativo.

Jido devuelve al llamador el mapa del resultado de una acción asíncrona.
En ExAgent, Jobs tiene además que preparar texto para una conversación.
[Resultado de Jido.Exec.await/2](https://jido-action.hexdocs.pm/Jido.Exec.html#await/2)

## Correlación por participante en eventos de Session (2026-11-22)

Un suscriptor JSON que filtraba por el campo público `participant_id`
perdía los siete eventos de miembros al iniciar la sesión, incorporar un
miembro, completar un turno, ceder otro y retirar un miembro. Session toma
el identificador de la transición que genera cada evento. El estado
compartido lo actualiza quien termina su
turno, mientras que el siguiente evento nombra a quien lo recibe. Leer
`state.current` para ambos habría atribuido el cambio a la persona equivocada.
Jido Signal también admite un atributo de correlación (`subject`) separado
de los datos de la señal. [Atributos de Jido Signal](https://jido-signal.hexdocs.pm/Jido.Signal.html)

Se conserva el campo del payload para los consumidores existentes. El sobre
BEAM admite el ID original, incluidos los términos propios de una sesión en
memoria. Para exportar identidades por JSON, la representación portable de
Session utiliza enteros y cadenas UTF-8. La correlación identifica al miembro
tanto si el checkpoint está confirmado como si sigue pendiente de acuse.

## Conversión del resultado para el evento terminal (2026-11-22)

El Server guarda el turno, prepara el evento terminal y después contesta
al llamador. En ETS, un encoder del host que lanzaba un término o salía al
convertir el resultado dejaba la revisión 1 confirmada, el Server caído y
el chat sin acuse. En otro caso los bytes que fallaban al convertir
`output` volvían a aparecer en `output_text`. El consumidor LiveView local
usa ese campo para mostrar la respuesta cuando no recibió deltas.

La conversión de cada campo trata los fallos síncronos del encoder como
las excepciones que ya admitía: marcador en la salida y `nil` en los
campos opcionales. El texto para la UI se obtiene de la misma conversión
que la salida. El host conserva el resultado original, incluso si su tipo
personalizado se codifica a una cadena. Capturar el fallo alrededor de
todo el envío habría descartado también las correlaciones, los contadores y
el estado del checkpoint. Jido Signal también ofrece una capa explícita de
serialización con Jason. [Serialización de señales en Jido](https://jido-signal.hexdocs.pm/Jido.Signal.Serialization.JsonSerializer.html)

## Coste de preparar una rotación explícita (2026-11-22)

Al crear una Session con política `:initiative`, identificar los miembros
omitidos requería buscar cada ID del roster en la lista de elegidos.
Duplicar de 4.096 a 8.192 participantes con el orden invertido cuadruplicó
el tiempo de un ciclo de arranque y parada en la sonda. Un `MapSet` temporal responde a esas
consultas con la misma igualdad exacta. La lista sigue determinando el orden
de los turnos y el snapshot conserva la lista y el cursor. AutoGen también
usa una secuencia de participantes y guarda el índice del siguiente turno.
[RoundRobinGroupChat de AutoGen](https://microsoft.github.io/autogen/stable/_modules/autogen_agentchat/teams/_group_chat/_round_robin_group_chat.html)

Una resta de listas habría cambiado el resultado de usar la política
directamente con IDs repetidos en el roster. Mantener el recorrido original
conserva su comportamiento y evita una segunda implementación para el caso
sin preferencias, que ya era lineal.

## Identidad de los participantes en la rotación (2026-11-22)

En una Session sin Store el roster admite términos de Elixir y los usa
como claves de mapa. Las tres políticas buscaban con `==` la posición
de un participante que salía, pero lo borraban con igualdad exacta. Con
`1` y `1.0` presentes se podía desplazar el cursor y repetir un turno.
La política supervisada también podía omitir un trabajador al compararlo
con el supervisor. Ahora las políticas integradas comparan los IDs igual
que el roster. La selección del primer supervisor por defecto se reserva
para la ausencia de la opción o un valor `nil`.
[Igualdad de claves en Map](https://hexdocs.pm/elixir/Map.html)

Restringir los IDs de las sesiones en memoria a cadenas y enteros habría
roto identificadores válidos, como las tuplas. Imponer un único actor en
el núcleo habría cambiado las reglas que puede implementar un `TurnPolicy`
del host. La instantánea JSON exige también que el actor guardado coincida
exactamente con un ID del roster; los IDs persistibles siguen siendo enteros
o cadenas UTF-8.

## Restauración del roster tras una baja confirmada (2026-11-22)

En las tres políticas integradas, el hijo de OTP volvía a ofrecer los
participantes iniciales tras un reinicio. Bastaba una baja confirmada en
ETS para obtener `:snapshot_roster_mismatch`; tras una caída real, el
supervisor agotaba su límite de reinicios. El snapshot ya contiene los
miembros, sus tipos y el cursor. Al restaurar, la plantilla del host sirve
para reanexar las referencias y los metadatos locales de los miembros que
siguen presentes. Un ID sobrante sin binding se ignora. Quien quiera usar
la plantilla como aserción de pertenencia puede cotejar el roster recuperado.

Vaciar la plantilla en cada recuperación perdería referencias y requeriría
cambiar la especificación del hijo tras cada baja. La misma regla sirve para
el reinicio automático y el arranque manual. Un binding ofrecido para un
miembro ausente sigue impidiendo la carga: aceptarlo podría introducir en
un snapshot v2 una continuación sin participante. Se conserva también el
rechazo de cambios de tipo. En Jido.Pod la topología persistida determina
qué miembros volver a enlazar con procesos. ExAgent recibe las referencias
vivas del host. [Topología y recuperación de Jido.Pod](https://jido.hexdocs.pm/pods.html)

## Fallos al convertir la salida de un códec de Session a JSON (2026-11-22)

Con un códec configurado, un error dentro de `encode/1` ya daba un diagnóstico
fijo. Si el códec devolvía una tupla sin encoder, Jason podía incluir el valor
en `CheckpointError.reason`. Un encoder que lanzaba un término lo exponía
también en `Session.health/1` y en el evento del turno. La conversión a JSON
ahora se ejecuta dentro del mismo manejador que el callback. Una captura en
el Store habría cambiado también el diagnóstico de errores del backend.
El host sigue recibiendo el resultado original de su operación y puede
reintentar el guardado de esa revisión. Jido también ejecuta la preparación
del checkpoint de la aplicación antes de entregarlo al adaptador de almacenamiento.
[Flujo de persistencia en Jido](https://jido.hexdocs.pm/Jido.Persist.html)

## Metadatos de los checkpoints de Server y Session (2026-11-22)

Los dos runtimes podían confirmar en ETS un snapshot con texto como
metadatos y rechazarlo al reiniciar. Con una función dentro de un mapa,
el turno se ejecutaba antes de descubrir el fallo al guardar. Al arrancar
con Store se usa el mismo JSON que lee el snapshot y se exige un objeto.
Comprobar solo `is_map/1` admitiría fechas, que Jason codifica como texto.
Volver a invocar el encoder en cada guardado permitiría que un encoder del
host produjera un valor distinto al validado.

El proceso conserva la proyección para los checkpoints ordinarios y los de
continuación, y el valor original para quienes consumen eventos. Si ambas
representaciones coinciden se reutiliza el término original. La validación
se aplica al arrancar el runtime. Las APIs directas de snapshot y Store
mantienen su contrato.

## Roles de la política de turnos supervisada (2026-11-22)

Una Session con trabajadores duplicados, ausentes o con el supervisor en la
rotación confirmaba el primer turno en ETS. Al reiniciar, el códec rechazaba
el snapshot. La política ahora comprueba los roles al inicializarse con la
misma regla que usa al restaurar. El host conserva el orden de los
trabajadores, puede dejar observadores fuera y puede añadir trabajadores
mediante `join/2`. Filtrar los IDs desconocidos habría ocultado errores
de configuración y cambiado la secuencia solicitada.

La validación también alcanza al uso directo de la política. Predeclarar
roles antes de incorporar participantes funcionaba en memoria, pero con
Store una incorporación intermedia podía dejar un checkpoint irrecuperable.
La alternativa portable es crear la sesión con el supervisor en el roster
e incorporar los trabajadores en el orden deseado. AutoGen también valida
que los participantes de un equipo tengan identidades distintas al crearlo.
[Construcción de equipos en AutoGen](https://microsoft.github.io/autogen/stable/_modules/autogen_agentchat/teams/_group_chat/_base_group_chat.html)

## Consultar la identidad de una sesión en ejecución (2026-11-22)

El escenario de cambio de turno usaba `:sys.get_state/1` para obtener el ID
necesario para suscribirse. `Session.health/1` ya devolvía el namespace y el
emisor. Añadir el ID permite construir el tema público a partir del PID en
una sola consulta. Un getter independiente duplicaría parte de esa lectura.
La consulta sigue comprobando las continuaciones vinculadas. Jido también
incluye el ID lógico en su consulta de estado.
[Jido.AgentServer.Status](https://jido.hexdocs.pm/Jido.AgentServer.Status.html)

## Identidad generada al supervisar Server y Session (2026-11-22)

Al reiniciar un hijo, OTP vuelve a ejecutar el arranque guardado en su
especificación. Generar el identificador en `init/1` hacía que un Server
registrado con el mismo nombre cargase otra clave del Store. En ETS se
perdían de vista los dos mensajes confirmados o una aprobación pendiente.
En una Session, el turno y el estado compartido volvían al valor inicial.

La especificación fija la identidad lógica y cada proceso genera su propio
`emitter_id`. Un suscriptor puede seguir el mismo tema después del reinicio
también cuando el host elige ejecución en memoria. Derivar la identidad del
nombre OTP habría acoplado las claves de almacenamiento a la elección de
registro. Jido ofrece búsqueda por ID en el registro de la instancia. ExAgent
puede reutilizar los argumentos de arranque que ya conserva el supervisor.
[Especificaciones de hijos en OTP](https://hexdocs.pm/elixir/Supervisor.html#module-child-specification)
[Registro de agentes en Jido](https://jido.hexdocs.pm/Jido.html#whereis/2)

Una especificación ya construida contiene la identidad de un solo hijo.
Para iniciar conversaciones independientes, el host crea una especificación
por conversación. Las especificaciones construidas por una versión anterior
siguen teniendo sus argumentos originales. Para recuperar una conversación
anterior, el host puede proporcionar el ID con el que se guardó. Un snapshot
incompatible puede agotar la intensidad de reinicios del supervisor, igual
que con una identidad explícita.

## Cuotas antes de ensamblar un archivo de memoria (2026-11-22)

`create`, `insert` y `str_replace` modifican un solo archivo. Una edición
rechazada en un archivo de 8 MB cargado de ETS reservaba un segundo binario
de unos 16 MB en OTP 29. Los tres comandos ahora comprueban el tamaño por
bytes de las partes, el número de archivos si se añade una ruta y el total
del ámbito si crece el contenido. Una vez admitida la edición, las partes
se unen y se entrega el nuevo mapa a la escritura condicional. Un control
exclusivo para sustituciones habría dejado el mismo coste en las inserciones.

La comprobación se hace después de localizar el texto o la línea y de
normalizar los saltos del fragmento insertado. El backend sigue cargando y
validando los archivos. La ventana de medición de asignaciones termina al
devolver el comando y cubre el proceso de la herramienta. [Medición de bytes de iodata en Elixir](https://hexdocs.pm/elixir/IO.html#iodata_length/1)

## Selección del ámbito antes de abrir la memoria (2026-11-22)

Cuando el selector consultaba un proceso ausente mediante `GenServer.call/3`,
el motivo del exit incluía los argumentos de la consulta. El manejador de
herramientas los conservaba en `RunError` y registraba el efecto como incierto
aunque el backend todavía no había recibido ninguna operación. Memory conoce
ese orden y puede informar del fallo conservando únicamente su clase. Capturar
el exit en todas las herramientas perdería esa distinción en herramientas que
ya hubieran escrito.

El alcance de esta garantía es la operación de memoria. Una consulta externa
iniciada por un selector con efectos tiene su propio resultado. El plugin de
memoria de Jido determina el espacio al montarse. En ExAgent, resolverlo por
llamada permite que una herramienta compartida use la identidad de cada
ejecución. [Selección del espacio en Jido Memory](https://jido-memory.hexdocs.pm/#namespace-behavior)

## Acuse de escritura y lectura de un backend de memoria (2026-11-22)

Un backend de prueba renombró un directorio en ETS y lanzó
`throw({:error, :conflict})` después de guardar los archivos. Repetir esa
operación perdería el resultado original. La captura en los callbacks
`load/2` y `store/4` conserva el término para el host y permite a la
herramienta distinguir una lectura fallida de una escritura sin acuse.
Antes, el manejador genérico de herramientas exponía el término en
`RunError` y la telemetría de memoria perdía el comando.

Una captura alrededor de `Memory.update/3` interceptaría también el
`throw` de la función de edición del host. La comprobación se queda en el
backend, que conoce el resultado del compare-and-swap. Jido Action ofrece
un predicado configurable para reintentar acciones. En Memory basta la
respuesta explícita de conflicto del almacén para decidir el reintento.
[Jido.Exec.run/4](https://hexdocs.pm/jido_action/Jido.Exec.html#run/4)

## Lectura por páginas de archivos de memoria (2026-11-22)

Leer las tres primeras líneas de un archivo de 200.001 líneas contaba
primero todos los saltos. El comando comparte ahora con la inserción el
cursor que encuentra el inicio de una línea. Desde ese byte enumera el
intervalo pedido con la numeración original. Llegar a EOF al buscar el
inicio también proporciona la cuenta exacta para el diagnóstico. El backend
sigue cargando el ámbito y validando sus archivos antes de la lectura.

Contar solo hasta el extremo solicitado con `Enum.count_until/2` también
abarató la primera página, pero recorrió dos veces el prefijo de las
páginas posteriores. En diez consultas por ETS a la página intermedia, esa
variante tardó 162 ms, frente a 77–81 ms con el cursor. La medición incluye
la validación del ámbito en OTP 29. El extremo `-1` conserva la lectura
hasta el final del archivo. [Rangos de la herramienta de memoria de Anthropic](https://platform.claude.com/docs/en/agents-and-tools/tool-use/memory-tool)

## Inserción por línea en archivos de memoria (2026-11-22)

Con un archivo de 200.001 líneas sembrado en ETS y un heap de 500.000
palabras, el proceso de la herramienta moría al insertar una línea. Con un
índice fuera de rango también moría antes de devolver el diagnóstico.
Contar los LF hasta el corte permite consultar la posición sin guardar
todas las líneas ni todas las coincidencias. El prefijo y el sufijo se
copian al nuevo binario. En un archivo CRLF, el comando convierte los
saltos del texto añadido a medida que lo recorre. El resultado completo
debe caber en memoria y sigue pasando por los límites y el CAS del backend.

Una lista de offsets también crecería con el número de líneas. El cursor
tardó 38–39 ms en seis inserciones cerca del final de un archivo LF de
100.000 saltos, frente a 63–67 ms con la división previa (OTP 29).
En 6.000 ediciones de un archivo CRLF de dos líneas el tiempo pasó de 21
a 26–27 ms. Son mediciones del comando sobre binarios locales. La posición
cero y la inserción tras una línea numerada corresponden a la interfaz de
memoria de Anthropic. [Comandos de memoria](https://platform.claude.com/docs/en/agents-and-tools/tool-use/memory-tool)

## Coste de comprobar los nombres de un objeto JSON (2026-11-22)

Jason entrega una lista de pares y ya ha interpretado los escapes de cada
nombre. Si al construir un mapa hay menos claves que pares, había un
duplicado. Tools y MCP usan ahora esa misma comprobación antes de recorrer
los valores. El mapa temporal solo sirve para contar. El receptor de stdio
todavía dispone de los pares de la raíz para atribuir el error a la petición
correcta. Dos nombres con secuencias Unicode distintas se conservan como
claves distintas. [Nombres de objetos en I-JSON](https://www.rfc-editor.org/rfc/rfc7493#section-2.3)

La alternativa de insertar cada clave por separado permite salir ante la
primera repetición, pero encareció los objetos válidos de 300 campos en
la sonda. La construcción del mapa de una vez benefició a los tres tamaños
válidos medidos. Tiene un coste en MCP cuando casi todas las claves de un
objeto se repiten: 15 rechazos con 8.192 entradas iguales pasaron de
8,4–8,5 a 10,9–11,2 ms en OTP 29. Ambas mediciones incluyen el parseo.

## Avisos de Jobs a partir de una lectura del estado (2026-11-22)

Una espera de cero milisegundos sobre un trabajo activo devolvió
`{:ok, job}` con estado `:running`. Enviar esa lectura con
`Jobs.notify_server/2` abrió un turno con el ID del trabajo y presentó
`unknown` como error. Al terminar el trabajo, entregar el recibo abrió
otro turno con el mismo ID. El helper de finalización comprueba ahora el
estado recibido antes de contactar al Server. La lectura anterior sigue
siendo una instantánea y el host puede volver a consultar el trabajo.

Cambiar solo el texto habría mantenido el turno prematuro. El Server
también admite mensajes de progreso intencionales, por lo que la comprobación
pertenece a Jobs. `Jobs.notification/1` puede formatear el progreso para
un envío explícito. Un recibo terminal puede entregarse varias veces si el
host lo envía varias veces. Jido AI también distingue el resultado de una
espera que agota su plazo de la operación que marca una petición como
completada. [Jido.AI.Request](https://hexdocs.pm/jido_ai/Jido.AI.Request.html#await/2)

## Una explicación por puntuación de Eval (2026-11-22)

Un evaluador que envolvía el resultado de `Eval.contains/1` en otro par
podía aprobar con 0,5 y perder la explicación que identificaba el término
ausente. La normalización recursiva también aceptaba omisiones anidadas.
Ahora una segunda envoltura produce un error de calificación, que queda
visible en el informe incluso con umbral cero. El contador de errores del
objetivo sigue midiendo los fallos al ejecutar los casos.

Elegir o concatenar las razones en la librería supondría atribuir un
significado nuevo a la envoltura. El evaluador que conoce ambos contextos
puede combinar los textos en un único par y propagar los errores que
reciba. Pydantic Evals también representa la explicación opcional junto
a un valor escalar en `EvaluationReason`.
[Evaluadores de Pydantic Evals](https://ai.pydantic.dev/api/pydantic_evals/evaluators/#pydantic_evals.evaluators.EvaluationReason)

## Estado del revisor al corregir un veredicto (2026-11-22)

Un adaptador tenía preparadas dos respuestas, la primera sin formato y la
segunda con FAIL. Judge volvía al estado inicial y la política por defecto
aceptaba el borrador tras leer dos veces la primera respuesta. El recordatorio
usa ahora el modelo devuelto por la primera revisión, tal como establece
el contrato de `Model.request/4`. La admisión de cada petición sigue pasando
por la ruta del revisor que corresponde a ese run.

Añadir el historial completo al recordatorio reenviaría la respuesta mal
formada. Guardar el modelo entre veredictos compartiría además el estado de
un caso de Eval con el siguiente. Basta con conservarlo entre las dos
peticiones del mismo veredicto. La corrección de formato es un patrón
comparable al feedback de validación de Pydantic AI.
[Validación de salidas en Pydantic AI](https://ai.pydantic.dev/output/)

## Opciones de escalado de Judge (2026-11-22)

En un run con permiso `:ask`, el revisor respondió ASK, pero el host había
escrito `:escalation` y nadie recibió la consulta. Al concatenar dos opciones
`:escalate`, se llamaba al primero de los dos callbacks. La lista de opciones
del aprobador se valida al construirlo, con la misma comprobación que el
validador de respuestas. El diagnóstico identifica las claves problemáticas
y omite sus valores. Una lista válida que carece de una opción obligatoria
conserva su `KeyError`.

Adivinar qué callback quería el host según el orden dejaría sin detectar
ambas configuraciones accidentales. El host puede expresar el reemplazo con
`Keyword.merge/2`. Elixir permite claves repetidas en una lista keyword y
`Keyword.get/3` devuelve la primera coincidencia.
[Listas keyword de Elixir](https://hexdocs.pm/elixir/Keyword.html#module-duplicate-keys-and-ordering)

## Texto de configuración de los revisores (2026-11-22)

Un criterio con un byte UTF-8 inválido producía un validador que aceptaba
el borrador con una sola petición al modelo principal. La preparación del
prompt del revisor fallaba y entraba en la política `on_error: :accept`.
Un criterio formado por espacios sí llegaba al revisor y podía obtener un
PASS sin expresar una regla de evaluación.

Los tres constructores comprueban el texto donde ya exigen la presencia
de `:criteria` o `:policy`. Aplican las reglas de espacio de `String.trim_leading/1`
y pasan al prompt los bytes originales del valor válido. Así se conservan
los saltos de línea y la indentación de una rúbrica. Cambiar `:on_error`
afectaría también a fallos de un revisor bien configurado y seguiría
permitiendo consultas con un criterio en blanco. El host sigue siendo
responsable de que la rúbrica evalúe el comportamiento que le interesa.
G-Eval también usa criterios escritos por el usuario para orientar la revisión.
[DeepEval G-Eval](https://deepeval.com/docs/metrics-llm-evals)

## Costes fraccionarios en el informe de consola (2026-11-22)

Con dos tokens de entrada a un céntimo por mil, Eval guardaba un coste de
0,002 céntimos y mostraba cero en consola. El subtotal parcial sí mostraba
el importe original. El formateador conserva la precisión de los totales
inferiores a 0,01 céntimos e imprime directamente los enteros. Convertirlos
a coma flotante también alteraba importes por encima de 2⁵³. Para los demás
totales decimales mantiene el redondeo a dos posiciones, que evita mostrar
artefactos de suma como `0.30000000000000004`. Un aviso genérico «menos de
0,01» impediría distinguir una ejecución de dos repeticiones del mismo caso.
La estimación y agregación siguen a cargo del runtime. LangSmith también
ofrece vistas del coste individual y agregado.
[Costes en LangSmith](https://docs.langchain.com/langsmith/cost-tracking)

## Empates al comparar evaluaciones repetidas (2026-11-22)

En tres casos comunes, el baseline aprobó uno de tres intentos y el
candidato tres de nueve. Ambos promedios eran un tercio, pero la suma de
las diferencias ya redondeadas producía −3,7 × 10⁻¹⁷. El criterio de CI
de la guía rechazaba el empate en una dirección y lo aceptaba en la otra.

`Eval.run/3` registra el mismo número de intentos por caso, incluidos los
fallidos. El total de intentos y el de casos permiten recuperar las
repeticiones de cada informe. Para los nombres compartidos se recuperan los
aciertos enteros, verificando que reproducen la tasa guardada. El promedio
usa ambos denominadores y redondea una vez. Los resúmenes parciales que
solo aportan tasas conservan su cálculo anterior. Una tolerancia fija
también ocultaría caídas reales pequeñas. La comparación por caso permite
ver qué casos empeoraron aunque la media empate. LangSmith también
compara experimentos por ejemplos compartidos.
[LangSmith](https://docs.langchain.com/langsmith/compare-experiment-results)

## Estado de los retornos con marcador de omisión (2026-11-22)

Una herramienta comunicó un resultado incierto y su diagnóstico excedió el
límite de retención. El historial conservó `:unknown`. Al perderse únicamente
la clave `status` durante la exportación, el snapshot se cargaba y Eval
puntuaba la ejecución como exitosa. El lector común exige el estado siempre
que haya un marcador de omisión válido, también si el contenido sigue presente
y el marcador se refiere al uso.

Los siete tags anteriores a v2.0.0 escribían retornos sin estado ni marcador.
Desde v2.0.0 los nueve tags revisados escriben el estado de todo retorno
marcado. Asignar `:unknown` por defecto también inventaría evidencia. Una
comprobación exclusiva de Eval dejaría a los consumidores de snapshots
expuestos al mismo error. Para recuperar un registro incompleto hace falta el
estado del productor original. LangChain también representa por separado el
contenido de la herramienta y su estado.
[LangChain ToolMessage](https://reference.langchain.com/python/langchain-core/messages/tool/ToolMessage)

## Atribución de resultados entre turnos en Eval (2026-11-22)

Dos chats reutilizaron el mismo ID para consultar pedidos distintos. Solo
se ejecutó la consulta del pedido 7. Al importar un historial recortado,
`Eval.tool_called/2` atribuyó ese éxito al pedido 9 del turno anterior.
Al evaluar por estado, cada parte de usuario cierra las llamadas pendientes.
Los resultados anteriores a esa parte conservan su puntuación, incluso
cuando comparten un mensaje con ella. La siguiente respuesta del modelo
abre su propio lote.

Validar el historial entero impediría puntuar llamadas completas dentro de
un fragmento. Si el recorte elimina también la frontera entre los turnos,
el evaluador solo dispone de los mensajes que entrega el host. En Jido AI
los resultados pertenecen al turno. DeepEval también permite evaluar una
llamada por sus parámetros de entrada y su salida.
[Jido AI](https://jido-ai.hexdocs.pm/2.0.0/turn_and_tool_results.html) ·
[DeepEval](https://deepeval.com/docs/metrics-tool-correctness)

## Tamaño del contexto estructurado (2026-11-22)

El contador de compactación medía cada resultado estructurado y esquema de
herramienta después de copiar su JSON a un binario contiguo. Solo necesitaba
su longitud. Medir directamente los bytes de la iodata que devuelve Jason
conserva los escapes, los encoders del host y el redondeo por valor. Una
aproximación basada en el tamaño de los términos de BEAM perdería esa
equivalencia en los umbrales. El coste de codificar el contenido permanece.

Jido AI distingue el historial canónico de la proyección que recibe el
modelo. LangChain documenta el uso de un contador aproximado al recortar el
contexto de cada petición. Aquí la comparación relevante es si el mismo
historial sigue produciendo la misma petición a ambos lados del umbral.
[Jido AI](https://jido-ai.hexdocs.pm/thread_context_and_message_projection.html) ·
[LangChain](https://reference.langchain.com/python/langchain-core/messages/utils/trim_messages)

## Consultas pendientes de Tool.Search (2026-11-22)

Dos turnos de un Server reutilizaron el mismo ID para buscar primero
`read_file` y después `archive_file`. El primer resultado contenía una lista
vacía. Al recortar la segunda llamada y conservar su resultado abreviado, el
modelo recibía `read_file`. La proyección ahora consume cada consulta cuando
llega el primer resultado o reintento de ese ID. Un mensaje de usuario borra
las pendientes en la posición de su parte. Cada llamada paralela conserva su ID.

La asociación local permite importar historiales parciales y aprovechar los
resultados que contienen nombres explícitos. Validar el historial entero
descartaría esos resultados. Si solo quedan texto abreviado y una llamada
ausente, hace falta repetir la búsqueda. Como referencia, Jido AI también
asocia los resultados de herramientas con el ID de llamada y el nombre.
[Jido.AI.Context](https://jido-ai.hexdocs.pm/Jido.AI.Context.html)

## Ventana de compactación por turnos de usuario (2026-11-22)

Una petición indicaba Madrid y una herramienta corrigió la ruta a Valencia
durante ese mismo turno. Al conservar los dos últimos mensajes, el resumen
de los primeros recibos iba delante del usuario activo. El lector del POST
de ReqLLM acababa leyendo Madrid como dato más reciente. El número de
mensajes de un turno depende de las llamadas, sus resultados y los reintentos.

Con `keep_recent: {:turns, n}`, el selector recorre desde el final los grupos
ya validados y cuenta las peticiones con una parte de usuario. El comienzo
del grupo que contiene el turno más antiguo protegido delimita la ventana.
Los enteros conservan la semántica de mensajes que permite resumir trabajo
dentro del turno activo. Cambiar el valor predeterminado aumentaría el
tamaño de petición de quienes dependen de esa compactación. Un compactador
externo también tendría que integrar el estimador de parámetros y el plazo
del resumidor. El ejemplo de memoria de sesión del SDK de agentes de OpenAI
también define los turnos a partir de los mensajes de usuario y conserva las
interacciones de herramientas que les siguen.
[Memoria de sesión y turnos en OpenAI Cookbook](https://cookbook.openai.com/examples/agents_sdk/session_memory)

## Validación de la petición compactada (2026-11-22)

La validación comprueba las instrucciones, la última petición de usuario,
las llamadas con sus recibos y la codificación JSON de la proyección.
Con el resumidor integrado, la capacidad repetía esa comprobación sobre
los mismos originales y el mismo resultado. En una petición con 150 recibos
estructurados retenidos, la segunda pasada recorría 302 mensajes.

El resumidor valida antes de guardar el texto y vuelve a validar la
proyección actual al reutilizarlo. Esto importa porque un recibo reciente
puede haber cambiado aunque el contenido resumido siga siendo idéntico.
La capacidad conserva la comprobación previa del historial y valida la
salida de cualquier otro módulo, incluso si éste llama al resumidor
integrado y luego altera la proyección. Reutilizar un veredicto entre
peticiones perdería esa garantía. La codificación JSON de un mismo valor
se presupone determinista. El número de invocaciones al encoder del host
puede disminuir. La distinción entre historial y petición proyectada
también aparece en la guía de contexto de Jido AI.
[Contexto y proyección en Jido AI](https://hex.pm/packages/jido_ai/2.3.0/files/guides/user/thread_context_and_message_projection.md)

## Orden del primer turno y las actualizaciones resumidas (2026-11-22)

Un Server con instrucciones guardó «Madrid» en su primera petición y
«Valencia» en la segunda. En el tercer chat, el cuerpo HTTP enviado por
ReqLLM situaba el resumen con Valencia delante del primer turno, todavía
fijado por sus instrucciones. Un lector que tomaba el último valor de la
conversación respondía Madrid. También ocurría al importar el historial JSON.

La selección usa los grupos completos de mensajes. Desde el turno activo
hacia cada extremo, el primer grupo que combina instrucciones con contenido
conversacional delimita los originales que pueden compartir un resumen.
El prefijo anterior conserva su posición tanto al crear el resumen como
al reutilizarlo o ampliarlo. Si el propio turno activo contiene las
instrucciones, el resumen de sus efectos posteriores sigue precediendo
a ese turno para conservar la última petición de usuario.

Mover el resumen sin acotar sus originales invertiría datos cuando hay
actualizaciones a ambos lados de un grupo fijado. Resumir cada intervalo
por separado exigiría más llamadas y varias entradas de memo por historial.
La selección mantiene una sola llamada y conserva más historial en esos
casos. La restauración de skills sigue anteponiendo el material cargado
a la conversación. Jido AI también proyecta su contexto en orden
cronológico y Pydantic AI documenta la sustitución de mensajes antiguos
por un resumen al preparar la petición.
[Proyección del contexto en Jido AI](https://hex.pm/packages/jido_ai/2.3.0/files/guides/user/thread_context_and_message_projection.md)
· [Procesamiento de historial en Pydantic AI](https://ai.pydantic.dev/message-history/)

## Texto guardado por el memo de compactación (2026-11-22)

Un resumidor devolvió un campo de 192 bytes de una respuesta HTTP de
2.097.495 bytes. Tanto Req como el adaptador de ReqLLM entregaron un
fragmento que mantenía vivo el cuerpo entero en el proceso del memo.
El texto se independiza del búfer de origen justo antes de enviar la
escritura al memo. Así también se evita retener el cuerpo en una escritura
en espera. Se reutiliza `Retention.detach_binary/1`, que conserva el
binario existente cuando ya ocupa sólo su tamaño visible.

El cambio afecta a las entradas nuevas o reemplazadas. Una lectura reutiliza
el resumen guardado y las entradas anteriores viven hasta su sustitución,
expulsión o reinicio del memo. La capacidad sigue contando conversaciones.
Jido AI representa la compactación como una sustitución del contexto.
En ExAgent el historial se conserva y el proceso que reutiliza resúmenes
puede sobrevivir al run que leyó la respuesta HTTP.
[Contexto y proyección en Jido AI](https://hex.pm/packages/jido_ai/2.3.0/files/guides/user/thread_context_and_message_projection.md)
· [Binarios compartidos en OTP](https://www.erlang.org/doc/apps/stdlib/binary.html#referenced_byte_size/1)

## Porciones de binarios en resultados estructurados (2026-11-22)

Cuatro llamadas devolvieron mapas con fragmentos de texto como claves y
valores. El historial ocupaba 5.898 bytes en formato externo de Erlang,
pero el Server conservaba cuatro búferes de 2 MiB después de la recolección
de basura. El mismo problema ya estaba resuelto para el texto directo. El
punto de retención comprueba el límite del resultado antes de recorrer sus
listas y mapas ordinarios, tanto en la confirmación como tras un cambio del
hook. Recoge una copia por porción distinta y reconstruye el resultado sólo
si encontró alguna. Así, una lista que reutiliza 1.200 veces la misma
porción de 400 bytes conserva una sola copia. Reconstruir siempre penalizaba
también los resultados que ya tenían binarios independientes. Los structs
del host conservan su representación y sus referencias internas.
Jido AI también distingue el resultado original de su proyección al modelo.
El tamaño del búfer es una propiedad de la representación binaria de OTP.
[Resultados de herramienta en Jido AI 2.0](https://jido-ai.hexdocs.pm/2.0.0/turn_and_tool_results.html)
· [Binarios en OTP](https://www.erlang.org/doc/apps/stdlib/binary.html#referenced_byte_size/1)

## Contenido de un retorno de herramienta al restaurar JSON (2026-11-22)

Al quitar `content` de un retorno guardado, el siguiente turno del modelo
recibía un resultado exitoso con valor nulo. Volver a guardar el historial
perdía también la evidencia de que faltaba la clave. El lector exige su
presencia en los dos formatos de retorno. El marcador de omisión puede
referirse sólo al uso, por lo que tampoco basta para deducir el contenido.
Los escritores de los 16 tags locales desde v0.1.0 hasta v2.3.0 incluyen
esta clave. Se mantiene el valor predeterminado de `status` para los
escritores antiguos que omitían ese otro campo. Un productor externo que
perdió el valor debe recuperarlo de su fuente. JSON distingue la propiedad
ausente de la que vale `null`, y Jido AI pide el contenido junto al nombre
y al ID para añadir un resultado al contexto.
[Valores nulos en JSON Schema](https://json-schema.org/understanding-json-schema/reference/null)
· [Resultados en Jido AI](https://jido-ai.hexdocs.pm/Jido.AI.Context.html#append_tool_result/5)

## Nombre del trabajo en el estado y el aviso (2026-11-21)

Un trabajo llamado `<<"bad", 255>>` ejecutó su efecto y terminó con éxito.
El Server rechazó su aviso con `:invalid_prompt` y leer `job_status` falló
con `:invalid_tool_result` al codificar el nombre. La API comprueba el texto
antes de enviar el trabajo y los dos constructores de herramientas lo
comprueban al capturar el nombre. Sustituir bytes al presentar los resultados
podría dar la misma etiqueta a dos nombres distintos. El host puede elegir
una codificación reversible cuando su identificador contiene bytes opacos.
Los nombres Unicode conservan sus bytes y el nombre vacío sigue siendo válido.
[Texto en JSON Schema](https://json-schema.org/understanding-json-schema/reference/string)

## Plazo del modelo que genera un resumen (2026-11-22)

En un Server con plazo de 250 ms por chat, el callback abrió otro run para
resumir. Su petición HTTP a ReqLLM terminó a los 861 ms. El callback de dos
argumentos puede entregar al modelo de resumen el plazo efectivo del chat o
uno más corto. El callback de un argumento sigue siendo válido. El dato
entregado es un instante monotónico local a la VM. Exponer el scope completo
habría añadido contratos de cancelación y contabilidad compartida. Pydantic AI
también permite consultar información del run en el hook que prepara una
petición al modelo.
[Contexto de petición en Pydantic AI](https://ai.pydantic.dev/message-history/)

## Plazo de la compactación con un memo ocupado (2026-11-22)

Con un plazo de 200 ms, suspender el memo hasta los 900 ms hizo que el run
iniciara el resumidor unos 700 ms después del vencimiento. La compactación
integrada recibe el plazo monotónico del scope activo, incluido el heredado
del padre. Limita cada espera de OTP al menor de cinco segundos y el tiempo
restante, y comprueba el plazo al entrar en el resumidor. La escritura
síncrona conserva la confirmación entre procesos que comparten el memo. Una
escritura asíncrona permitiría acumular actualizaciones sin esperar al
almacén. Un timeout puede dejar una actualización ya enviada pendiente.
Los callbacks del host siguen ejecutándose en el proceso del run.
[Tiempos de espera de Agent](https://hexdocs.pm/elixir/Agent.html#get/3)

## Capacidad del almacén de resúmenes (2026-11-22)

Una aplicación que pidió `max_entry: 1` conservó resúmenes de tres
conversaciones. Al volver a la primera, el almacén todavía tenía su
resumen. Repetir `:max_entries` también podía seleccionar el límite mayor.
El arranque valida las dos opciones documentadas antes de crear el Agent.
Elegir el último duplicado seguiría haciendo depender la capacidad del orden
de dos configuraciones. El host puede fijar la prioridad con `Keyword.merge/2`.
El registro por nombre sigue a cargo de OTP y el supervisor recibe su propia
especificación de hijo.
[Especificaciones de hijos en Elixir](https://hexdocs.pm/elixir/Supervisor.html#child_spec/2)

## Localizar una llamada repetida dentro de un lote (2026-11-22)

En un lote que buscó París, Lima, Lima y París, el modelo recibió un
aviso con dos recuentos para la misma herramienta y carecía de una referencia
para distinguir sus resultados. Tras revisión, la nota indica las
posiciones 4 y 3 de la respuesta anterior. Se cuenta desde uno sobre
todas las llamadas a herramientas, incluidas las que tienen argumentos
inválidos o quedan fuera del filtro. Reproducir argumentos o identificadores
en la nota habría añadido datos del host al texto proyectado. Solo cambia
el aviso cuando el nombre es ambiguo en ese lote. Si una conversación
atraviesa la actualización, al reconstruir un aviso antiguo de este tipo
puede cambiar el prefijo enviado al proveedor. El historial conserva el
orden de llamadas necesario para calcularlo.

## Igualdad de argumentos en el aviso de repetición (2026-11-22)

Al alternar claves átomo y string dentro de una lista de objetos, dos llamadas
de búsqueda dieron recuentos distintos en vivo y uno común tras restaurar el
mismo prefijo JSON. El aviso compara los términos decodificados. El callback
también puede distinguir esos mapas. Para adaptadores que trabajan con JSON,
la guía construye la llamada con una representación uniforme desde el origen.
Normalizar cada mapa de todo el turno volvería a recorrer cargas ya validadas
en cada petición. Comprobar sólo las claves de la raíz dejaría sin resolver
el caso anidado. OpenClaw cuenta llamadas consecutivas con argumentos
canónicos. En ExAgent el recuento abarca la tarea desde el último mensaje de
usuario y el aviso deja la decisión al modelo.
[Detección de llamadas repetidas en OpenClaw](https://docs.openclaw.ai/tools/loop-detection)

## Integridad de las pistas de recuperación de OutputLimit (2026-11-22)

Con un resultado de 1.810 bytes y un límite de 256, una pista con un ID
de 600 caracteres consumía toda la vista previa. El modelo recibía una
clave incompleta para la siguiente llamada. Tras revisión se conserva la
pista entera si cabe y se recupera la vista previa habitual si excede el
espacio disponible. Marcar el prefijo como truncado seguiría consumiendo
el presupuesto sin proporcionar una clave utilizable.

El cambio afecta al comportamiento documentado en 2.3.0 para las pistas
demasiado largas. Los hosts que esperaban un prefijo pueden devolver una
instrucción breve con una clave completa. Debe tratarse como cambio
incompatible al versionar una publicación. Las pistas que caben y los
resultados sin pista conservan sus bytes. Las pruebas ejercitan el ajuste
exacto, un byte de exceso y el corte dentro de un carácter multibyte.

## Opciones repetidas en el límite de salida (2026-11-22)

Al añadir los valores generales después de `max_bytes: 256`, una herramienta
envió al modelo 1.024 bytes y los dejó en el historial. Repetir `:tools` podía
excluirla del límite. El constructor comprueba cada par al entregarlo a
`struct!/2`, que sigue validando los campos y puede detener la lectura de
opciones en la primera clave desconocida. La comprobación sólo guarda los
nombres vistos. Una aplicación que combina dos configuraciones elige la
prioridad con `Keyword.merge(defaults, overrides)`, igual que en `Tool.Search`.

## Coste de comprobar el tamaño de un resultado de herramienta (2026-11-21)

El hook de `Tool.OutputLimit` devolvía el resultado original cuando cabía en
`:max_bytes`, pero primero recorría su contenido para validar UTF-8. En un
binario, `byte_size/1` permite decidir directamente ese caso, incluido el
límite exacto. Cuando hay que recortar, se valida el texto completo, también
la pista que pueda devolver el host. Para resultados estructurados se mide
una codificación JSON. Las comprobaciones del núcleo sobre el resultado
siguen ejecutándose al entregar la respuesta de la herramienta.

## Nombres de herramienta devueltos por un hook (2026-11-22)

Un hook conservó `list_logs` de dos resultados. En vivo, una clave `:tools`
hacía repetir la consulta original y una clave `:name` hacía omitir la entrada.
Tras guardar y cargar el mismo historial JSON, se ofrecía sólo `list_logs`.
El buscador lee ambos campos en mapas planos con claves átomo o string. Un
nombre átomo se interpreta según su valor JSON, incluidos los casos de nulo
y booleano. Así se evita volver a codificar las descripciones o invocar los
encoders de structs en cada petición. Los hooks conservan el término que
devolvieron. Jido AI también distingue el resultado original de la proyección
que se envía al modelo.
[Resultados de herramientas en Jido AI](https://jido-ai.hexdocs.pm/2.0.0/turn_and_tool_results.html)

## Consulta efectiva al restaurar una búsqueda (2026-11-22)

Un hook cambió `read_file` por `archive_file`. La búsqueda encontró este
último, pero dos resultados distintos dieron la misma vista previa de texto.
El historial permite recuperar los nombres del mapa devuelto o repetir la
consulta registrada por el modelo. Volver a ejecutar el hook podría invocar
código del host con otro contexto. Conservar el mapa mediante el filtro por
nombre de `OutputLimit` resuelve el caso con el formato de historial actual.
Jido AI distingue el resultado de ejecución del contenido proyectado al modelo.
La búsqueda de Claude conserva referencias de herramientas en la conversación.
[Resultados de herramientas en Jido AI](https://jido-ai.hexdocs.pm/2.0.0/turn_and_tool_results.html)
· [Referencias en la búsqueda de Claude](https://platform.claude.com/docs/en/agents-and-tools/tool-use/tool-search-tool)

## Coste de búsqueda en catálogos de herramientas (2026-11-22)

En un catálogo de 201 herramientas, una búsqueda sin aciertos mostraba
200 nombres sin indicar que faltaba uno. Ahora el mensaje distingue el
prefijo de una lista completa al separar las primeras 200 entradas del
resto. No necesita contar el catálogo. Tras comprobar los nombres exactos,
una consulta sin palabras puntuables puede producir ese aviso directamente,
ya que los tres niveles de puntuación darían cero. La lista sirve para
formular otra búsqueda. Introducir cursores como los de `tools/list` en MCP
añadiría una operación de paginación a una herramienta que busca en un
catálogo local ya cargado.
[Paginación de MCP](https://modelcontextprotocol.io/specification/2025-11-25/server/utilities/pagination)

Los nombres son únicos en el catálogo. Al reunir las coincidencias exactas,
alcanzar el límite o encontrar todos los nombres solicitados hace innecesario
leer el resto. La búsqueda conserva el orden del catálogo con un mapa
temporal de los nombres de la consulta. La alternativa con `Stream.filter`
y `Enum.take` también se detenía antes, pero tardaba más en encontrar una
herramienta al final del catálogo. Jido Discovery ofrece búsqueda por
identificador sobre un catálogo persistente. Para esta consulta de ExAgent
basta el índice que ya reside en la capacidad. [Jido Discovery](https://jido.hexdocs.pm/Jido.Discovery.html)

`Tool.Search` normaliza las palabras sólo si ningún nombre coincide
exactamente. Para puntuar un campo, recorre las palabras únicas de la consulta
si son tantas o menos que las del campo. Así evita construir un conjunto
temporal por puntuación. Cuando el campo es menor, calcula la intersección.
Recorrer siempre la consulta encarecía las búsquedas largas sin coincidencias.
La lista de palabras vive durante una búsqueda y sirve también al reconstruir
una oferta desde un resultado truncado. El índice conserva su formato.

## Fallos del codec de modelo en una continuación (2026-11-22)

Un `throw` de `dump` al capturar un paso detuvo el writer aunque el
registro seguía intacto. En restauración, un `raise` de `load` podía
etiquetar un registro válido como un frame inválido. La revisión situó
la captura de estos fallos en `Frame`, donde también pasan la cancelación
y la reconciliación. Capturarlos sólo en el writer dejaría esas rutas
expuestas. Se conservan los errores explícitos de guardado y los de
normalización JSON. El host puede identificar un fallo de carga con
`:model_state_not_restorable` y reintentar con el codec corregido.
La estructura del frame y la identidad de su modelo se comprueban antes
de cargarlo. El esquema persistido conserva su versión.

Si la captura inicial de un delegado falla, el writer descarta el hijo
vacío que acababa de admitir en el ámbito. Aún no ha enviado la escritura
al Store. Las pruebas comprueban el reintento con el mismo identificador,
la revisión del registro del paso y la lectura posterior con un codec válido.

## Fallos de identidad del modelo al abrir un ámbito (2026-11-22)

Al abrir un ámbito, el runtime consulta `system/1` y `model_name/1`
del adaptador. Un `throw` en esta consulta durante un paso persistido
derribaba el writer y el llamador recibía `:continuation_owner_lost`.
Tras la revisión, el ámbito captura las excepciones, throws y exits de
estos callbacks en el punto común de admisión de raíces e hijos. Un
rescate limitado al paso dejaría expuesta la delegación. El host puede
clasificar el fallo con `{:model_request_failed, :invalid_model_identity}`.
El motivo omite el término del adaptador que antes aparecía en algunos
fallos de ejecución. La consulta sigue siendo síncrona. Las pruebas
cubren ambos callbacks, el contador de peticiones y el reintento del
paso tras recuperar el adaptador.

## Admisión de candidatos ejecutables en Fallback (2026-11-22)

Un grupo aceptaba una ficha `LLMDB.Model` como respaldo. Tras el 503
del primario, el intento de llamar a la ficha levantaba
`UndefinedFunctionError`. Comprobar los tres callbacks obligatorios al
admitir el árbol permite corregir la configuración antes de la primera
petición. Resolver fichas implícitamente en el grupo ocultaría la elección
de opciones del adaptador. El host puede usar `Model.resolve/2` o pasar
un adaptador construido directamente. La comprobación acepta módulos
que implementan los callbacks sin declarar el behaviour.

Al abrir el ámbito de ejecución, el agente consultaba la identidad del
primer modelo antes de validar el grupo. Un grupo vacío fallaba en
`system/1` y un segundo candidato inválido llegaba a contar una petición.
Tras la revisión, el ámbito valida sus opciones y después pide a `Model`
que compruebe el árbol antes de consultar la identidad. Aplicarlo sólo en
el constructor dejaría sin cubrir los structs modificados y los pasos que
un writer adjunta a un ámbito existente. `run/3` y `run_stream/3`
devuelven `{:model_request_failed, {:invalid_option, campo}}` con cero
peticiones. Los hosts que clasificaban esos fallos como `:execution_failed`
pueden usar el campo para identificar la opción. Si la validación explícita
de una continuación detecta el error primero, devuelve `{:invalid_option, campo}`.
Las pruebas comprueban también que un fallo de admisión al adjuntar un
paso permite liberar su reserva y conserva el árbol del ámbito.

Los resultados de un candidato también pueden aportar otro modelo. Una
respuesta con un struct no ejecutable se rechaza antes de usarla. Si el
struct llega en un error del proveedor, se conserva el error y se termina
con el último estado válido. Las regresiones cubren ambos modos de
petición, grupos anidados y validación explícita del historial.

## Vencimiento durante la selección de Fallback (2026-11-22)

Una petición con el plazo agotado ejecutaba cuatro validadores de
compatibilidad y devolvía un error de historial en los modos buffered
y streaming. Comprobar el reloj al despachar dejaba este recorrido
abierto cuando todos los candidatos se descartaban. Ahora la selección
consulta el plazo antes de cada validador, también en grupos anidados.
Si el último descarte consume el tiempo restante, se devuelve el error
del último intento despachado o un timeout total si no lo hubo.
Un grupo que agota el plazo antes de despachar permite así conservar
el error y el estado de su padre. La comprobación explícita de
compatibilidad al restaurar sigue evaluando el historial. El plazo
de una petición permite terminar un callback que ya empezó.

## Palabras Unicode en la búsqueda de herramientas (2026-11-22)

La consulta `última` perdía la herramienta cuyo argumento era
`fechaÚltimaCompra`. La consulta `खोज` tampoco encontraba una
descripción con esa misma palabra. La separación de camelCase usaba
límites ASCII y la marca vocálica dividía la palabra en dos fragmentos.
Tras revisión, el buscador reconoce la transición de minúscula o dígito
decimal a mayúscula Unicode y mantiene las marcas dentro de las palabras.
Añadir sinónimos manualmente habría exigido cambiar los catálogos de
cada host. En caliente se puede reconstruir la capacidad para reindexar
sus términos. Los resultados estructurados guardados siguen seleccionando
sus nombres originales. Al reconstruir una consulta desde un resultado
acortado se aplican las reglas de búsqueda del catálogo en uso.

## Herramientas ya descubiertas en una conversación (2026-11-21)

Al preparar cada petición, buscar cada nombre del historial desde el principio
de la oferta repetía el mismo recorrido. El buscador reúne los nombres
pendientes, toma la primera definición ofrecida de cada uno y consulta el
inventario para los que falten. Emite las herramientas en el orden en que
se descubrieron. Indexar todo el catálogo en cada turno también aceleraba
el caso de muchos nombres, pero encarecía la recuperación de uno solo.
Jido Discovery mantiene un catálogo de componentes en `:persistent_term`.
En ExAgent la definición ofrecida puede cambiar en cada petición por una
capacidad anterior. La resolución vive sólo durante esa petición.
[Catálogo de Jido Discovery](https://jido.hexdocs.pm/Jido.Discovery.html)

## Configuración del buscador de herramientas (2026-11-21)

Con seis herramientas que coincidían, una errata en `:max_results` o un
segundo límite añadido con `++` ofrecían cinco esquemas en el siguiente
turno aunque el host hubiera indicado uno. `Tool.Search.new/1` valida las
claves antes de indexar el catálogo y nombra las opciones incorrectas en el
error. Elegir siempre el último duplicado habría cambiado qué límite se
aplica sin detectar las erratas. El host puede resolver las prioridades
con `Keyword.merge/2`.

Jido Discovery llama `:limit` al máximo de resultados de una consulta.
En ExAgent, `:max_results` determina cuántas herramientas diferidas puede
incorporar cada búsqueda al contexto del modelo. La carga bajo demanda
también se usa en la herramienta de búsqueda de Claude.
[Jido Discovery](https://jido.hexdocs.pm/Jido.Discovery.html#module-filtering-options)
· [Búsqueda de herramientas de Claude](https://platform.claude.com/docs/en/agents-and-tools/tool-use/tool-search-tool)

## Continuidad del catálogo MCP entre páginas (2026-11-21)

Un nombre registrado permitió obtener la primera página del servidor A y
la segunda de B en una sola llamada a `Client.tools/1`. También se mezclaron
dos catálogos del mismo proceso tras un 404 y una reconexión que reutilizó
el identificador de sesión HTTP. El cliente asocia cada cursor recibido con
su PID y su generación. Comprueba ambos datos al admitir la siguiente página,
antes de enviar el cursor original al servidor. El PID distingue sustituciones
y la generación distingue reconexiones. Una comprobación posterior a la
respuesta ya habría enviado el cursor al nuevo destino.

El llamador sigue acumulando las páginas. El servidor puede modificar su
catálogo durante una misma sesión. MCP especifica cursores opacos y su uso
dentro de la sesión. ExMCP admite pasar el cursor a la operación de listado;
ExAgent sigue las páginas dentro de una sola llamada pública.
[Paginación de MCP](https://modelcontextprotocol.io/specification/2025-06-18/server/utilities/pagination)
· [Opciones de paginación de ExMCP](https://ex-mcp.hexdocs.pm/0.9.1/changelog.html)

## Plazos de MCP desde el inicio hasta el cierre (2026-11-21)

En stdio, el mismo plazo excesivo permitió iniciar con una respuesta ya en el
buzón y produjo `:timeout_value` cuando la respuesta llegó 10 ms después.
En HTTP, el cliente pudo completar el handshake y fallar en el cierre antes
de enviar `DELETE` al servidor. La validación inicial de los dos plazos cubre
el ciclo de vida completo, incluidos los guardianes locales y las esperas
que se pasan a Finch. Truncar el valor adelantaría el plazo elegido por el
host. Dividir la espera en tramos requeriría coordinar también los del
transporte. El máximo se aplica a las opciones que acaban en `receive`.

La especificación MCP recomienda fijar un plazo por petición. Jido MCP 2.0
también sitúa los plazos del cliente en la configuración del endpoint. El
máximo concreto de ExAgent procede de la espera finita de Erlang.
[Ciclo de vida MCP](https://modelcontextprotocol.io/specification/2025-06-18/basic/lifecycle#timeouts)
· [Configuración de Jido MCP 2.0](https://hex.pm/packages/jido_mcp/2.0.0/files/README.md)
· [Espera de Erlang](https://www.erlang.org/doc/system/expressions.html#receive)

## Espera del llamador antes de enviar una mutación (2026-11-21)

En OTP 28 y 29, un chat con una espera de 4.294.967.296 ms llegó al buzón
del Server antes de que `receive … after` rechazara el plazo. El modelo
se ejecutó y la respuesta llegó después de la excepción. En OTP 29, el
mismo plazo dejó encolado el cierre de un procesador con un span pendiente.
Capturar la excepción al salir de `GenServer.call` sería demasiado tarde
para retirar esas órdenes. Las dos APIs comprueban el intervalo en el
llamador. Cero sigue siendo una espera válida que puede vencer después del
envío. Jido Exec también distingue la espera del resultado de la cancelación
del trabajo.
[Semántica de receive en Erlang](https://www.erlang.org/doc/system/expressions.html#receive)
· [Jido.Exec.Async](https://jido-action.hexdocs.pm/Jido.Exec.Async.html)

## Cierre del stream al entregar el terminal (2026-11-21)

El consumidor puede suspender su enumeración al recibir el resultado y
conservar la continuación para más tarde. Con 64 resultados ya entregados,
el propietario aún tenía 64 monitores y cada guardián esperaba otro mensaje.
`RunStream.next/1` cierra ahora el recurso cuando recibe el terminal, antes
de devolverlo al reductor. El guardián ya ha enviado el resultado y el
worker ha terminado el trabajo que lo produjo. El propietario usa el mismo
protocolo de cierre que al detenerse antes de tiempo y retira su monitor.
Una vez entregado el terminal, el cierre de `Stream.resource/3` es
idempotente. Esto evita un mensaje `DOWN` pendiente que podría quedar si el
guardián saliese por su cuenta. La espera de emergencia ante un guardián
ocupado pasa a preceder a la entrega del terminal. Una suspensión anterior
al terminal sigue permitiendo pedir el siguiente elemento.
[Continuaciones de Enumerable](https://hexdocs.pm/elixir/Enumerable.html#t:continuation/0)
· [Ciclo de tareas en Jido Exec Async](https://jido-action.hexdocs.pm/Jido.Exec.Async.html)

## Correlación de un intento en Telemetry (2026-11-21)

Dos llamadas con el mismo agente, prompt e ID lógico pueden solaparse y
terminar en orden inverso. El colector necesita asociar cada terminal al
inicio que registró. Los tres eventos de run comparten ahora el campo
estándar `telemetry_span_context`. Al reanudar, el ID lógico permanece y el
contexto de telemetría se renueva. El valor usa el generador de IDs de
ExAgent. Una referencia BEAM producía un error al codificar en JSON unos
metadatos que Jason aceptaba antes del cambio. El texto opaco conserva
esa posibilidad. Jido Exec usa `:telemetry.span/3` para delimitar la
acción. ExAgent conserva su emisión explícita para que un `RunError`
devuelto siga produciendo el evento `:exception` con la razón proyectada.
[Telemetry](https://telemetry.hexdocs.pm/telemetry.html#span/3)
· [Jido Exec](https://jido-action.hexdocs.pm/execution-engine.html)

## Telemetría de un intento pausado por aprobación (2026-11-21)

En un ciclo con aprobación y reanudación, los handlers de Telemetry recibían
dos inicios y un cierre. Un contador de intentos activos seguía marcando uno
después de completarse el registro. La pausa confirmada cierra el intento
con el evento `:stop` y el estado del resultado, igual que el span de
OpenTelemetry. Un evento exclusivo para la pausa habría exigido otra
suscripción para cerrar el contador. Cada duración mide el intento que acaba
de devolver el control. El uso y los pasos se toman del resultado del run,
que recupera los totales anteriores al reanudar. Esto permite filtrar por
`:succeeded` para contabilizar el total de la ejecución una vez. Jido Exec
también distingue el resultado mediante metadatos de su evento de cierre.
[Eventos de spans en Telemetry](https://telemetry.hexdocs.pm/telemetry.html#span/3)
· [Jido Exec](https://jido-action.hexdocs.pm/execution-engine.html)

## Relojes de los eventos de ejecución (2026-11-21)

Los handlers del host pueden fechar un inicio con el reloj de sistema de
la VM y medir duración con el monotónico. `run` usaba el origen arbitrario
del monotónico como fecha Unix. En Jobs, una tarea podía vencer mientras
el gestor emitía el inicio y producir una duración de microsegundos. Ahora
la admisión toma ambas muestras antes de pedir la tarea al supervisor. El
evento de inicio y `Job.started_at` proceden de la misma muestra. La fecha
de fin usa también el reloj de sistema de la VM. El tiempo hasta que el
gestor procesa el terminal incluye las esperas del supervisor y del buzón.
Trasladar la emisión del inicio antes de crear la tarea también cambiaría
cuándo puede empezar el trabajo. Se conserva el orden de emisión.
Jido Exec usa los spans de Telemetry para medir acciones. Aquí el intervalo
del trabajo atraviesa dos callbacks del gestor, con un único timestamp
monotónico guardado en el registro de trabajos activos.
[Telemetry](https://telemetry.hexdocs.pm/telemetry.html#span/3)
· [Jido Action](https://jido-action.hexdocs.pm/configuration.html#telemetry-integration)

## Memoria retenida por el nombre de un trabajo (2026-11-21)

`Jobs.start/4` recibe el nombre en cada envío. Un nombre dinámico puede
ser una vista de un binario que el host acaba de procesar. Jobs reutiliza
la misma copia condicional que aplica al resultado y al error una vez que
admite el trabajo. El registro y los eventos de telemetría comparten ese
nombre desde el inicio. Esperar hasta el final prolongaría la referencia
durante la ejecución. Truncarlo alteraría los datos del host. La función
del trabajo y sus consumidores gestionan sus propias referencias. En Jido
Action el nombre forma parte de la definición compilada de la acción.
[Binarios en OTP](https://www.erlang.org/doc/apps/stdlib/binary.html#referenced_byte_size/1)
· [Jido.Action](https://jido-action.hexdocs.pm/Jido.Action.html)

## Revisión confirmada en un acuse del Store (2026-11-21)

Una eliminación confirmada consume la fila en la revisión esperada. El
adaptador devuelve `record: nil, receipt: nil, replayed: false`. En la
prueba de un adaptador que conservaba la fila, un recibo con digest y
revisión correctos bastaba para que la poda informara de éxito. El Store
valida el acuse de borrado por separado. Una lectura posterior podría
observar otra escritura sobre la misma clave. El adaptador es quien
confirma el cambio dentro de su transacción. Jido Storage también dispone
de una operación específica para borrar un checkpoint. En PostgreSQL,
el adaptador de ExAgent comprueba la clave devuelta por `DELETE … RETURNING`.
[Jido.Storage.ETS](https://jido.hexdocs.pm/Jido.Storage.ETS.html#delete_checkpoint/2)
· [PostgreSQL DELETE](https://www.postgresql.org/docs/current/sql-delete.html)

Un adaptador que releía el registro después de confirmar una intención
de modelo podía devolver juntos el recibo de la revisión 3 y una cancelación
de la revisión 4. El Writer aceptaba el acuse como nuevo e invocaba el modelo.
El Store comprueba ahora que el recibo corresponde al sucesor de la revisión
esperada y que un acuse nuevo devuelve esa misma revisión del registro.
Un replay admite un registro posterior para recuperar el recibo original.

La comprobación usa los datos del acuse. Otra lectura abriría una ventana
para que el registro volviera a cambiar. El adaptador sigue siendo responsable
de efectuar la transacción atómicamente. Los cambios posteriores a un acuse
coherente pueden coincidir con el despacho. PostgreSQL ofrece
`RETURNING` para obtener los datos escritos dentro de la propia operación.
[Filas modificadas en PostgreSQL](https://www.postgresql.org/docs/current/dml-returning.html)

## Paginación tras claves físicas largas (2026-11-21)

Con un cursor de 4.097 bytes, el Store entregaba una primera página válida
y rechazaba la segunda. Puede ocurrir con snapshots clásicos y con
continuaciones: los escapes JSON y Base64 de un namespace de 512 bytes
pueden producir una clave física de más de 4 KiB.

El host conserva el cursor y devuelve el binario completo al adaptador.
Esto permite retomar el recorrido incluso después de eliminar la fila
que marcaba el límite de página. Truncar la clave perdería su posición
exacta en el orden del backend. Un límite fijo mayor dejaría fuera otros
IDs clásicos válidos. El límite por página sigue siendo de 100 filas físicas.
DynamoDB también usa la última clave evaluada como punto de partida
exclusivo de la siguiente consulta.
[Paginación de DynamoDB](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/Query.Pagination.html)

## Identidad de la operación de poda (2026-11-21)

Un recibo del host podía ocupar `delete-2` en la revisión 2 de un
registro cancelado. Cada pasada de poda devolvía `:operation_conflict`.
La poda busca el primer ID libre empezando por la revisión leída. Con
N recibos bastan N+1 candidatos. El Store sigue comprobando los recibos,
la identidad del registro y la revisión al aplicar la operación. Reservar
un prefijo exigiría cambiar los IDs que el host puede usar hoy.

Jido separa la persistencia mediante un adaptador de almacenamiento.
Oban permite acotar la poda de trabajos terminales por edad y cantidad.
En ExAgent cada borrado de la página también queda condicionado a la
revisión que se leyó.
[Persistencia de Jido](https://jido.run/docs/concepts/persistence) ·
[Poda en Oban](https://oban.hexdocs.pm/Oban.Pruner.html)

## Reintentos que ofrece la consulta de una ejecución (2026-11-21)

`get/2` ofrecía reintentar una petición en curso, aunque el Store exigía
que la ejecución estuviera en estado incierto. También ofrecía peticiones
antiguas sin los datos necesarios para repetirlas. La consulta y la
autorización comparten las condiciones que se pueden decidir con el
registro. El vencimiento se comprueba con el reloj del Store al aplicar la
operación. Duplicar ese cálculo en la consulta introduciría otro reloj.

Jido Exec decide si repetir una acción a partir de su fallo. Step Functions
expone la elegibilidad de redrive en los detalles de una ejecución. En ExAgent
la vista de administración ofrece los intentos elegibles en la revisión leída.
[Jido Exec](https://jido.run/docs/concepts/execution) ·
[Detalles de redrive](https://docs.aws.amazon.com/step-functions/latest/dg/redrive-executions.html)

## Evidencia de un intento retirado (2026-11-21)

Al autorizar un reintento se crea una relación entre dos intentos. Confirmar
después el original permitía perder su incertidumbre histórica y reanudar
con la respuesta tardía. La proyección del modelo y la transición atómica
comprueban el ID retirado. La reconciliación de herramientas también exige
un intento incierto activo en el Store. El recibo existente se consulta
antes de aplicar una transición nueva. Revocar un reintento ya autorizado
requeriría una decisión explícita con su propio recibo.

Jido Exec clasifica los fallos que admiten reintento. Step Functions añade
los eventos de una reejecución al historial existente. En ExAgent el ID
permite atribuir la evidencia a un intento concreto.
[Jido Exec](https://jido.run/docs/concepts/execution) ·
[Redrive de Step Functions](https://docs.aws.amazon.com/step-functions/latest/dg/redrive-executions.html)

## Autorización de la reconciliación de modelos (2026-11-21)

La reconciliación construía la propuesta y validaba el modelo en un solo
paso. Una solicitud denegada podía ejecutar el codec y el preflight del
adaptador. Cuando el perfil la rechazaba, ese error se devolvía antes de
consultar la política.

La proyección portable se prepara primero porque la política recibe ese
payload. Tras autorizarlo se comprueba la plantilla y se ejecutan el codec
y el preflight. Esto conserva el formato del comando y de su recibo.
Pasar los datos crudos al autorizador cambiaría las decisiones de las
políticas que inspeccionan el payload. Los errores de forma y proyección
preceden a la autorización. Una propuesta autorizada todavía puede fallar
la validación. El recibo del Store confirma el cambio.

Jido Exec usa etapas de validación de datos antes de ejecutar una acción.
En Temporal autogestionado, el frontend consulta el autorizador
configurado antes de invocar la operación. La reconciliación de ExAgent
aplica esa separación al payload que necesita la política del host.
[Ejecución de acciones de Jido](https://jido.run/docs/concepts/execution)
[Autorización en Temporal](https://docs.temporal.io/self-hosted-guide/security)

## Estado visible de callbacks durables sin confirmar (2026-11-21)

La consulta de estado para un registro reclamado solo consideraba
intenciones del modelo o de una herramienta. Tras perder el acuse de
admisión de un callback, el filtro `:executing` omitía el registro aunque
la recuperación del lease lo clasificara después como incierto.

La consulta y el listado usan el mismo predicado que la recuperación.
`:executing` indica evidencia persistida de una intención o callback
sin confirmar. El callback puede seguir esperando el acuse o su proceso
haber terminado. `:claimed` identifica un registro reclamado sin esa
evidencia. Las vistas de operador pueden agrupar los dos estados si
quieren mostrar todos los registros reclamados. Un estado adicional
obligaría a los consumidores a agrupar tres valores para esa misma vista.

Jido consulta el estado del proceso con `AgentServer.status/1`. Temporal
distingue la descripción de una ejecución de su índice de visibilidad.
ExAgent calcula ambos resultados de consulta con la misma regla sobre
el registro que lee.
[Estado del agente en Jido](https://jido.hexdocs.pm/Jido.AgentServer.html#status/1)
[Visibilidad de Temporal](https://docs.temporal.io/visibility)

## Subtotal estimado al preparar el paso siguiente (2026-11-21)

Con coste parcial, el Writer usaba el coste total conocido y omitía el
subtotal. Composition ejecutaba el mapper y adjuntaba el siguiente nodo
antes de detectar un límite alcanzado. Flow llegaba a ejecutar su codec.
En ambos, la admisión ya detenía el despacho.

El Writer, el Scope y la validación de transiciones ahora eligen el coste
desde el mismo ledger. En modo estimado usan el subtotal y en estricto
el coste completo. Compartir esa decisión evita que una selección local
vuelva a divergir. Cada comprobación conserva su contador y su momento
de lectura. En Composition, el rechazo temprano aparece en `:prepare`
y el registro queda en el prefijo anterior. Un registro con el nodo ya
adjunto conserva la comprobación de admisión y despacho.

Jido AI rechaza señales según las peticiones y tokens de una ventana.
Pydantic AI aconseja acompañar el tope de coste de un tope de peticiones
cuando faltan precios. ExAgent aplica el subtotal registrado a cada
sucesor del mismo ámbito.
[Cuotas en Jido AI](https://jido-ai.hexdocs.pm/retrieval_and_quota.html#5-quota-rewrite-behavior)
[Límites de coste en Pydantic AI](https://pydantic.dev/docs/ai/production/#how-do-i-bound-cost-and-runaway-loops)

## Recuperación entre pasos de una Composition (2026-11-21)

Una composición podía confirmar el resultado de A, perder el acuse y
quedar lista tras recuperar un lease vencido. El formato 10 rechazaba la
reanudación entre pasos aunque el anterior admitía ese punto.

El preflight admite los cursores inicial y entre pasos del formato 10
si el registro está listo, la frontera está abierta y el árbol contiene
solo nodos completados con resultados disponibles. También exige
ausencia de aprobaciones y efectos sin resolver. El Scope importa el
ledger confirmado con esos nodos cerrados. El Writer prepara el siguiente
paso bajo el mismo ID y un nuevo intento, reutilizando los resultados
guardados. Esta ruta usa las transiciones y el formato existentes.
El presupuesto activo agotado sigue impidiendo un claim. Un mapper cuyo
input no se confirmó puede ejecutarse de nuevo.

Jido Action define un contrato de datos para cada paso. Temporal reutiliza
el resultado registrado de una actividad al reconstruir un workflow. En
ExAgent, el prefijo confirmado y su contabilidad se recuperan por el
cursor y el árbol persistidos.
[Acciones de Jido](https://jido.run/docs/concepts/actions)
[Historia de workflows de Temporal](https://docs.temporal.io/workflows)

## Límites de la revisión de salida durable (2026-11-21)

Judge ejecutaba la revisión de una salida durable en otro run, fuera del
cupo de peticiones y del plazo del ejecutor. Una salida por herramienta
completaba con una sola petición contabilizada aunque ambos modelos
hubieran respondido. También ocurría con un límite solo en la composición.

Judge y Advisor comparten la comprobación de autoridad para modelos que
corren por separado. Si la revisión queda fuera del cupo por falta de
descriptor durable, la validación falla también con `on_error: :accept`.
Solo se conoce la incompatibilidad al ejecutar el callback opaco de
validación, una vez que el modelo principal produce la salida. El
registro queda reclamado con la respuesta del ejecutor y sin resolución
de salida. Los límites guardados se vuelven a aplicar al restaurar.

Con una revisión separada permitida, cada petición usa el plazo del
ámbito y conserva el tratamiento de los errores ordinarios del revisor.
Su uso queda fuera de la contabilidad del run. Un paso de revisión con
identidad durable y veredicto explícito puede compartir el cupo. Incluir
esa petición desde el callback exigiría asociarla a una intención
persistida, como en una delegación.

Jido AI convierte el exceso de cuota en un rechazo de petición. Pydantic
AI documenta cómo sumar el uso de un verificador al run que revisa.
[Cuotas en Jido AI](https://jido-ai.hexdocs.pm/retrieval_and_quota.html)
[Verificación de objetivos en Pydantic AI](https://pydantic.dev/docs/ai/harness/goal/)

## Autoridad de modelo en consultas durables de Advisor (2026-11-21)

Con `request_limit: 1`, el modelo principal agotaba la plaza y el asesor
aún recibía una petición. Después de restaurar una aprobación ocurría lo
mismo aunque el contador respetara el límite almacenado. El modo durable
lanza la consulta aparte y aporta el uso reportado cuando vuelve la tool,
así que el ámbito que aplica los límites no puede reservar esa petición.

El ámbito comprueba si el run o sus ancestros imponen un límite de
peticiones, tokens, coste o concurrencia de modelo. En ese caso Advisor
devuelve un aviso y omite la consulta incluso si queda margen. Un límite
exclusivo de herramientas ya cuenta la invocación a Advisor. Las consultas
separadas permitidas heredan el plazo y aportan uso por la vía existente.

Una lectura de saldo antes de abrir un run separado dejaría que dos
consultas compartieran la última plaza y perdería su correlación al
restaurar. Reservar una petición solo en memoria dejaría una operación
sin intención en el registro. Para admitir un Advisor dentro de un
presupuesto durable hace falta una delegación con identidad y evidencia
persistidas. El guard cubre este componente del framework. El IO que el
host implemente dentro de sus propios callbacks depende de su política.

Jido AI intercepta peticiones según la cuota del ámbito. Pydantic AI
aplica el uso y los límites compartidos a las consultas de su asesor local.
[Cuotas en Jido AI](https://jido-ai.hexdocs.pm/retrieval_and_quota.html)
[Uso del asesor en Pydantic AI](https://pydantic.dev/docs/ai/harness/advisor/#usage-failures-and-observability)

## Cancelación de Jobs sin acuse (2026-11-21)

El trabajo podía quedar detenido aunque `Jobs.cancel/2` propagara un exit
con los términos de la llamada y `cancel_job` informara de un almacén
indisponible. La sonda reprodujo la pérdida de acuse con el almacén vivo
y devolviendo después el trabajo en estado `:cancelled`.

Las dos mutaciones de Jobs comprueban la disponibilidad local antes del
envío y acotan las salidas de la llamada. Si falta la respuesta a una
cancelación, el host recibe `:result_unconfirmed` y la herramienta devuelve
un aviso con el ID para consultar el estado. El aviso deja que el agente
consulte antes de tomar otra decisión. Un trabajo terminal retenido se
devuelve al repetir la cancelación dirigida a su ID. Una caída entre la
consulta de disponibilidad y el envío puede producir un resultado no
confirmado aunque el almacén ya haya caído.

Jido separa la petición de cancelación de la espera del terminal. Temporal
documenta que un workflow aún puede completar tras recibir una cancelación.
[Cancelación y espera en Jido](https://jido.hexdocs.pm/await.html#cancellation)
[Cancelación de workflows en Temporal](https://docs.temporal.io/develop/go/workflows/cancellation)

## Renderizado de la transcripción acotada (2026-11-21)

Judge, Advisor y Eval preparaban el texto de todo el historial antes de
aplicar el límite de la transcripción. Eso incluía decodificar argumentos
y codificar resultados estructurados que el segundo modelo nunca recibía.

Un recorrido cronológico numera y empareja las llamadas y sus resultados.
Después se construye el texto desde las entradas recientes hasta determinar
qué cabe. El último mensaje del usuario sigue fijado y los huecos se cuentan
por su posición original. El índice requiere trabajo lineal y una entrada
que se examine aún puede necesitar una codificación completa. El orden y la
invocación de encoders personalizados dependen de las entradas examinadas.
Un límite por número de mensajes cambiaría el texto de la transcripción.
Guardar JSON entre proyecciones ampliaría el estado retenido.

Jido AI ofrece una ventana por mensaje al proyectar su contexto. Pydantic AI
documenta cómo seleccionar mensajes recientes antes de solicitar al modelo.
[Proyección de mensajes en Jido AI](https://jido-ai.hexdocs.pm/thread_context_and_message_projection.html)
[Procesamiento del historial en Pydantic AI](https://pydantic.dev/docs/ai/core-concepts/message-history/#keep-only-recent-messages)

## Fallo del callback de aprobación antes de invocar la herramienta (2026-11-21)

Un `raise`, `throw` o `exit` en `:approve` llegaba al mismo manejador que
una interrupción de la herramienta. El historial decía `:unknown` y
`RunError.unconfirmed_effect?/1` indicaba que podía haber ocurrido un efecto.
La sonda observó cero invocaciones y cero eventos de inicio.

El ámbito de ejecución captura el fallo al resolver los callbacks. El run
conserva el nombre y la causa acotada en `{:tool_approval_failed, name, cause}`.
La herramienta queda `:not_executed` con un aviso fijo en el historial. Una
denegación explícita permite al modelo adaptar su plan. Capturar también las
consultas al ámbito mezclaría fallos del callback con los de la reserva.
La fase puede seguir siendo incierta si la tarea muere asíncronamente.

Jido AI distingue el fallo de sus callbacks previos del resultado de la
acción. Pydantic AI resuelve la aprobación antes de ejecutar la herramienta.
[Callbacks de herramientas en Jido AI](https://jido-ai.hexdocs.pm/tool_calling_with_actions.html)
[Aprobaciones en Pydantic AI](https://pydantic.dev/docs/ai/tools-toolsets/deferred-tools/)

## Límites compartidos del revisor de salida (2026-11-21)

Con `on_error: :accept`, Judge aceptaba un borrador si el revisor no podía
entrar por falta de una plaza o de un estimador para su modelo. También lo
aceptaba cuando la respuesta del revisor carecía de las métricas o del coste
que exigía la contabilidad estricta.

Judge reconoce los rechazos de concurrencia y contabilidad del ámbito
compartido. El `RunError` conserva el motivo concreto como `:judge_failed`,
junto al uso y las peticiones ya contabilizados. El fallo del proveedor
sigue la política `:on_error`. Volver a validar toda la contabilidad al
salir de cualquier validador aplicaría otra política a esos fallos del
proveedor y a validadores ajenos a Judge.

Jido AI expone el rechazo de cuota como un motivo propio. Pydantic AI
documenta cómo cargar las peticiones de un verificador al uso compartido.
[Rechazos de cuota en Jido AI](https://jido-ai.hexdocs.pm/retrieval_and_quota.html)
[Verificación de objetivos en Pydantic AI](https://pydantic.dev/docs/ai/harness/goal/)

## Claves únicas en la salida JSON nativa (2026-11-21)

ReqLLM entregaba intacto el texto con claves repetidas. Al convertirlo
directamente en un mapa, Jason ya había escogido un valor cuando JSON Schema
y Ecto comprobaban la salida. En la sonda, ordenar de otra forma los valores
de una misma clave cambió el resultado del run.

La salida nativa usa la misma lectura con claves únicas que los argumentos
de herramientas. La comprobación incluye objetos anidados y nombres que
coinciden tras interpretar escapes. El error `uniqueKeys` usa el presupuesto
de corrección existente. Revisar el mapa después de decodificarlo perdería la
evidencia, igual que ocurre cuando el adaptador solo entrega un objeto ya
normalizado. Al reanudar desde una respuesta reconciliada se aplica el mismo
control al validar su texto.

I-JSON define la igualdad de nombres tras interpretar escapes. Jido AI
también ofrece generación con esquema sobre ReqLLM, y Pydantic AI aplica un
presupuesto de corrección al validar la salida nativa.
[I-JSON §2.3](https://www.rfc-editor.org/rfc/rfc7493.html#section-2.3)
[Generación de objetos en Jido AI](https://jido-ai.hexdocs.pm/Jido.AI.html#generate_object/3)
[Corrección de salidas en Pydantic AI](https://pydantic.dev/docs/ai/core-concepts/retries/#output-retries)

## Resultado de un candidato de Fallback (2026-11-21)

Un adaptador devolvía un `Message.Response` con una llamada de herramienta y
un mapa como estado. El grupo envolvía ese mapa en su propio struct. Server
ejecutaba la herramienta, conservaba el grupo inválido y fallaba el siguiente
turno antes de consultar al modelo.

Fallback comprueba la forma del éxito buffered antes de guardar el estado o
entregar la respuesta. El error `{:invalid_model_result, result}` termina el
intento y el Server conserva el grupo válido. Los adaptadores deben devolver
un `Message.Response` y el struct del modelo. Comprobar el grupo en el core
llegaría después de envolver al hijo y dejaría expuesto el uso directo de
`Model.request/4`. La marca interna de preflight solo se acepta de otro
Fallback. La validación de aquí cubre la forma del retorno del callback.

Jido Exec valida la forma del retorno en su frontera de ejecución. Pydantic
AI permite definir cuándo una respuesta válida pero inadecuada abre otro
intento. En ExAgent el retorno malformado es un error terminal del adaptador.
[Ejecución en Jido](https://jido.run/docs/concepts/execution)
[Fallback en Pydantic AI](https://pydantic.dev/docs/ai/capabilities/model-fallback/)

## Propietario de una enumeración suspendida (2026-11-21)

Reanudar desde otro proceso dejaba la llamada esperando un fragmento que
llegaba al buzón del dueño. Intentar el cierre desde ese proceso detenía
el stream incluso cuando el dueño quería continuar. La guía ya exigía
reanudar y cerrar en el proceso que empezó a enumerar.

El puente comprueba ese proceso antes de pedir el siguiente evento o
cerrar. Ambos intentos devuelven un `ArgumentError` inmediato y el dueño
conserva su continuación. Construir el enumerable y empezar a recorrerlo
en otro proceso sigue siendo válido. Transferir una continuación activa
requeriría reasignar los monitores y entregar los mensajes ya encolados.
Jido Action y Elixir también comprueban quién espera un resultado
asíncrono que pertenece a un buzón concreto.
[Espera en Jido Action](https://jido-action.hexdocs.pm/Jido.Exec.html#await/2)
[Propiedad de Task en Elixir](https://elixir.hexdocs.pm/Task.html#await/2)

## Capacidad para notificaciones de Jobs (2026-11-21)

Con `max_running: 1` y `max_finished: 1`, seis trabajos consecutivos
dejaron seis avisos bloqueados. Los callbacks conservaban 300.000 bytes
de los resultados, aunque el almacén solo retenía un trabajo. Un aviso
a un Server ocupado también ocupa su proceso mientras espera el acuse.

Cada trabajo que pide aviso ocupa una plaza desde la admisión. El
gestor cuenta los trabajos en curso con callback y los avisos cuyo
proceso monitoriza. Usa `max_running` como tope para ambos presupuestos
por separado. Cuando termina el proceso del aviso, la plaza se libera.
Si una espera o la cancelación suprime el aviso, basta con retirar el
trabajo en curso. La expulsión del historial conserva la cuenta de los
avisos que siguen activos. Un trabajo sin aviso usa solo la capacidad
de ejecución. Los hosts pueden recibir `:busy` antes de arrancar otro
trabajo con aviso y seguir consultando los resultados retenidos.

Limitar el lanzamiento del callback descartaría un aviso ya acordado.
Una cola de avisos requeriría otra política de retención. La admisión
acotada permite conservar el envío actual y el almacén volátil. Una
actualización en caliente empieza a contar los avisos lanzados por el
código nuevo. Para aplicar el límite también durante el despliegue,
deja terminar los callbacks previos antes de actualizar.

Jido Signal acota por separado señales pendientes y entregas aún sin
acuse. Oban aplica límites locales de ejecución a sus colas.
[Suscripciones de Jido Signal](https://jido-signal.hexdocs.pm/Jido.Signal.Bus.PersistentSubscription.html#start_link/1)
[Concurrencia de colas en Oban](https://oban.hexdocs.pm/defining_queues.html)

## Plazo de Jobs con el gestor ocupado (2026-11-21)

Una sonda posterior demoró únicamente el vigilante. Un callback con plazo
de 250 ms terminó después de 310 ms y el gestor publicó su respuesta como
`:succeeded`. El trabajador comprueba ahora el mismo reloj monotónico al
terminar la preparación del resultado. Descarta las respuestas tardías,
incluidos los errores normalizados. Hacer esta comprobación al recibir el
mensaje descartaría también resultados puntuales en un gestor ocupado.
El vigilante puede interrumpir el envío en el límite. El host sigue
reconciliando los efectos que el trabajo pudiera haber realizado.

Con el gestor suspendido, un trabajo de 300 ms siguió vivo hasta que
la sonda lo liberó a los 600 ms. Ejecutó el efecto y terminó como
`:succeeded`. El mensaje del temporizador quedó en el buzón del gestor.
Cuando este lo procesó, `Task.shutdown/2` encontró el resultado encolado.

Un proceso monitoriza el gestor y el task antes de ejecutar el callback.
Al vencer el plazo, marca su causa y envía `:kill` al task. El gestor
conserva el resultado si el task ya lo había enviado. Clasifica como
`:timeout` la salida `:killed` marcada, incluso si la llamada a cancelar
se encoló primero. Si el task termina primero, el vigilante también sale.
Si muere el gestor, el vigilante envía el corte y termina. La publicación de estados y
avisos sigue a cargo del gestor. Un `:kill` externo prácticamente simultáneo
al vencimiento puede atribuirse al plazo si el vigilante marca antes de recibir
el `DOWN`. Los efectos ya ejecutados permanecen y el código nativo no
interrumpible puede retrasar la salida.

Un timer directo con `:kill` dejaría la misma señal que una muerte externa.
Se conserva la supervisión actual con un vigilante local a cada trabajo.
Oban también programa una señal de corte al ejecutor. Jido Action ofrece
plazos en la ejecución y en la espera del resultado.
[Ejecutor de Oban](https://github.com/oban-bg/oban/blob/v2.24.1/lib/oban/queues/executor.ex#L128)
[Plazos de Jido Action](https://jido-action.hexdocs.pm/Jido.Exec.html)

## Identificadores de participantes persistidos en Session (2026-11-21)

Con ETS, incorporar un ID que el snapshot JSON no podía representar dejaba
el nuevo participante en memoria y la revisión sin confirmar. Reintentar
el checkpoint repetía el error y la sesión tampoco podía retirar el ID.
Un roster inicial con el mismo problema hacía fallar el primer guardado.

Con un Store, la validación del roster exige enteros o cadenas UTF-8 al
arrancar y al incorporar participantes. Se usa el error de roster existente
antes de llamar a la política o cambiar el roster. La aplicación conserva
la identidad original del participante. Convertir IDs dentro de Session
podría hacer coincidir un entero y una cadena que antes eran distintos.
Las sesiones en memoria siguen aceptando términos no nulos. El formato del
snapshot y el tratamiento de errores de capacidad o de IO se conservan.

Jido.Pod admite nombres de nodo atom o string en su topología persistida.
Temporal permite validar una actualización antes de incorporarla al historial.
[Topologías de Jido.Pod](https://jido.hexdocs.pm/pods.html#live-mutation)
[Actualizaciones de Temporal](https://docs.temporal.io/encyclopedia/workflow-message-passing#for-write-requests)

## Resultados posprocesados durante un lote de herramientas (2026-11-21)

Una herramienta ya había terminado `Tool.OutputLimit` mientras una
hermana seguía bloqueada. Al cancelar Server, el historial, el snapshot
ETS y la siguiente petición al modelo recibían los 8.197 bytes del
resultado previo al hook. El productor del lote ahora observa las tareas
al terminar y publica sus resultados acotados en el callback de progreso
del run ordinario. También puede informar antes de un rechazo que evitó
ejecutar la herramienta. El historial final se arma en el orden original.

El productor envía esas actualizaciones antes del terminal del lote
desde el mismo proceso. Publicarlas desde cada tarea complicaría
correlacionarlas con ese terminal. Un ACK adicional dentro de la tarea
consumiría parte de su plazo. El callback sigue siendo síncrono en el
dueño y puede retrasar los ACK de herramientas todavía en curso, por lo
que se omiten actualizaciones idénticas. La evidencia previa al hook
protege el efecto si se interrumpe ese hook. En los runs con continuación
se conserva la evidencia del escritor hasta resolver el lote.

Jido AI ofrece una señal terminal por herramienta. LangGraph ofrece
actualizaciones de estado por nodo. ExAgent usa el callback de snapshots
existente para que Server pueda retener la última observación.
[Señales de Jido AI](https://jido-ai.hexdocs.pm/signals_namespaces_contracts.html)
[Streaming de LangGraph](https://docs.langchain.com/oss/python/langgraph/streaming)

## Cancelación de tareas de Server que atrapan salidas (2026-11-21)

Una tarea de modelo que atrapaba `:shutdown` agotó los cinco segundos
de `abort_run/2` y bloqueó el inicio de un turno en un segundo Server durante la
espera en el supervisor compartido. Las tareas de Server usan
`shutdown: :brutal_kill` con la terminación síncrona de OTP. La muerte
del dueño ya usaba `:kill` para esas tareas. El nuevo modo se aplica
también si se apaga su supervisor. Así la cancelación sigue esperando al
proceso directo antes del cierre del escritor durable y de publicar el
evento terminal.

Enviar `:kill` directamente desde Server también eliminó la espera en
la sonda. Esa opción introduciría otro manejo del monitor que ya usa
OTP para terminar la tarea. Jido ofrece una petición de cancelación cooperativa
y `await/2` para observar el terminal. Temporal permite decidir cuándo
esperar la confirmación de una actividad. En Server se conserva la espera
del proceso local. Los monitores siguen limpiando sus descendientes.
El supervisor todavía puede esperar a un NIF no interrumpible y un
servicio remoto puede completar trabajo ya enviado.
[Cancelación en Jido](https://jido.hexdocs.pm/await.html#cancellation)
[Cancelación de actividades en Temporal](https://nodejs.temporal.io/api/interfaces/common.ActivityOptions#cancellationtype)

## Respuesta provisional de streaming sin observador de progreso (2026-11-21)

Cada fragmento de un run directo volvía a concatenar todo el texto y el
razonamiento acumulados. Solo `:on_progress` lee esa vista en caliente.
Sin callback, el run conserva los fragmentos y actualiza la última
lectura del ámbito. Un error todavía materializa la respuesta provisional
con su uso y su subtotal. Conservar la lectura del ámbito permite
informar el último subtotal observado si el proceso del ámbito desaparece.

Jido AI publica deltas y respuesta final en señales distintas, y
`streamText` del AI SDK ofrece un callback por fragmento. ExAgent ya
distingue esos deltas de los snapshots completos. Server y `run_stream/3`
usan estos snapshots para poder informar progreso cuando cae el worker.
Reducir su frecuencia cambiaría esa evidencia. Mientras se pida un
snapshot completo por fragmento, copiar los prefijos sigue siendo trabajo
acumulativo dentro del límite existente.
[Streaming en Jido AI](https://jido-ai.hexdocs.pm/2.1.0/Jido.AI.Directive.LLMStream.html)
[Streaming en Vercel AI SDK](https://ai-sdk.dev/docs/reference/ai-sdk-core/stream-text)

## Prioridad de las notas de memoria al iniciar un agente (2026-11-22)

Con un archivo de 80 kB en `archive.md` y un presupuesto de 160 bytes,
el agente recibía las dos rutas pero quedaba fuera el contenido de
`preferences.md`, aunque cabía entero. La opción aditiva
`:priority_paths` del host coloca los archivos elegidos delante del resto.
Renombrar la nota habría cambiado la ruta que usa el agente. Implementarlo
en cada host habría duplicado el escape y el cómputo de bytes.
La opción omitida o vacía mantiene el orden y los bytes de la precarga
existente. La selección comparte el límite y el corte en el primer archivo
que no cabe. Un mismo perfil puede incluir notas que aún no existen en
todos los ámbitos. Las rutas duplicadas tras normalizar se rechazan antes
de leer la memoria.

## Opciones de precarga de memoria (2026-11-21)

Una errata en `:max_bytes`, una clave de texto o dos valores para el
presupuesto hicieron llegar al modelo una nota que el presupuesto
explícito excluía. `Memory.preload/3` aplica la validación de opciones de
`Memory.tool/2` antes de leer el backend. Un aviso habría permitido enviar
el texto. El host puede resolver precedencias con `Keyword.merge/2`.

## Coste de renderizado de la memoria precargada (2026-11-21)

Un archivo sembrado por el host de 425.000 bytes y con cierres repetidos
agotaba el heap del lector, aun con un presupuesto de 200 bytes que
dejaba ese archivo fuera. La precarga comprueba primero una cota inferior
con los bytes del texto y su marco. Si cabe, comprueba el tamaño final
tras escapar. A partir del primer descarte solo prepara el listado.
Así conserva el mismo prefijo, con sus marcos y orden, y evita construir
entradas que no llegarán al modelo.

La selección por presupuesto también deja archivos disponibles bajo
demanda en Pydantic AI Harness. Imponer un tope nuevo sobre toda la
respuesta cambiaría el texto que ya esperan los hosts. La mejora acota
el trabajo de escape por el presupuesto de entradas. Cargar, validar y
ordenar todavía requiere todo el scope. [Memoria en Pydantic AI Harness](https://pydantic.dev/docs/ai/harness/memory/)

## Confirmación de escrituras de memoria (2026-11-21)

Un backend ETS aplicó una edición y perdió la confirmación. El aviso anterior
se guardaba como un resultado exitoso y el modelo recibía otro turno. El
resultado de la herramienta pasa a `:unknown` con un motivo fijo y la
continuación queda `:uncertain`. Así el host decide si puede reconciliar
el efecto con evidencia de la escritura. Una lectura inmediata puede
adelantarse a una edición todavía pendiente.

El CAS puede reintentar `:conflict`, que acredita que ese intento fue
rechazado antes de escribir. El resto de fallos de store no acredita el
resultado y termina el run. Un aviso que permitiera continuar conservaría
la confirmación engañosa. Los rechazos de comandos, los fallos de lectura y
el estado de telemetría `:unavailable` conservan su contrato. Temporal
también trata la idempotencia como requisito para reintentar efectos cuya
confirmación se ha perdido. [Actividades de Temporal](https://docs.temporal.io/activity-definition)

Un ACK con versión negativa, cero con archivos o la versión positiva
anterior también hacía avanzar el modelo tras una edición en ETS. La
frontera de `Memory` comprueba el recibo con la versión esperada y reserva
cero para la ausencia, también en `load/2`. Un scope presente requiere un
token positivo nuevo incluso en una escritura de contenido idéntico. Una
relectura adicional podría observar el resultado de otro escritor. El
backend conserva la responsabilidad de emitir tokens que no haya usado
antes. Jido Memory documenta la escritura mediante registros canónicos y
LangGraph mantiene la memoria compartida en el Store. El recibo de ExAgent
vincula el CAS de ese Store de memoria con el resultado de la herramienta
en la continuación. [Escrituras en Jido Memory](https://jido-memory.hexdocs.pm/using_jido_memory.html#canonical-write-path) [Persistencia en LangGraph](https://docs.langchain.com/oss/python/langgraph/persistence)

## Entorno del subproceso MCP por stdio (2026-11-21)

Una sonda con un Port real mostró que el hijo recibía variables destinadas
al anfitrión. También mostró que el formato binario documentado de `:env`
fallaba en OTP y que el error de arranque incluía sus argumentos. Ahora el
cliente valida la configuración y convierte el entorno explícito a
charlists antes de abrir el Port. El error del BIF se reduce a un motivo
conocido. Un servidor conserva solo los nombres de ejecución permitidos
para su OS y los añadidos por el host. La comparación de nombres en
Windows ignora mayúsculas y minúsculas. La sonda de proceso se verifica en
POSIX.

La allowlist por defecto y las variables explícitas siguen el mismo criterio
que el SDK Python y ExMCP, usado por Jido.MCP. Dejar la reducción como opt-in
mantendría el envío implícito a los servidores existentes. `:inherit`
permite conservar el comportamiento anterior para un servidor de confianza.
[SDK Python](https://github.com/modelcontextprotocol/python-sdk/blob/main/docs/client/transports.md)
[ExMCP stdio](https://ex-mcp.hexdocs.pm/ExMCP.Transport.Stdio.html)

OTP aplica las bajas y sobrescrituras sobre el entorno al abrir el Port.
Una variable nueva añadida por el host entre la lectura de nombres y el
arranque puede escapar al filtro. Un lanzador externo para reemplazar el
entorno de forma atómica requeriría calificar otro ejecutable y su canal
para las credenciales. El subproceso conserva los permisos del anfitrión.
Si cambia la semántica de un endpoint persistido, el host actualiza su
versión. La referencia del endpoint sigue identificando esa semántica.
[Opciones de open_port/2](https://www.erlang.org/doc/apps/erts/erlang.html#open_port/2)

## Claves JSON duplicadas en MCP por stdio (2026-11-21)

Tras ejecutar una herramienta, una respuesta con dos miembros `isError`
decidía el outcome durable según el orden en el JSON. Stdio y HTTP comparten
la conversión de objetos ordenados que detecta duplicados también dentro
de objetos y arrays, con los escapes ya resueltos. [RFC 7493 §2.3](https://datatracker.ietf.org/doc/html/rfc7493#section-2.3)

En stdio un duplicado solo se atribuye a una petición con un único ID raíz
válido en un mensaje de respuesta. La llamada directa recibe
`:duplicate_json_key` y una herramienta descubierta queda incierta. Las
tramas sin correlación inequívoca, los pings y las notificaciones mal
formados se ignoran. Cerrar el transporte afectaría a peticiones que
todavía pueden recibir una respuesta válida. La cota se sigue aplicando
antes de decodificar.

## Respuesta JSON-RPC contradictoria por stdio (2026-11-21)

Una respuesta con `result` y `error` para el mismo ID cerraba la continuación
como exitosa y abría un segundo turno del modelo. El decodificador de stdio
rechaza ahora esa combinación por presencia de las claves. Esto coincide con
la regla de exclusión que ya aplica HTTP. [JSON-RPC 2.0, respuestas](https://www.jsonrpc.org/specification#response_object)

El cliente devuelve `:invalid_jsonrpc` a la llamada directa y registra un
outcome incierto en la herramienta descubierta. El ID permite resolver solo
esa petición y conservar las demás. Ignorar la respuesta obligaría a esperar
al timeout. El host debe verificar el efecto remoto antes de repetir. El
alcance se limita a estos dos miembros, con la tolerancia de versión y claves
duplicadas de stdio fuera del cambio. Una migración a ExMCP, que proporciona
el protocolo en la última versión de Jido.MCP, requeriría cualificar sus
transportes y su integración con las continuaciones. [Jido.MCP 2.0](https://hex.pm/packages/jido_mcp/2.0.0/files/README.md)

Un `error` sin código entero y mensaje de texto se confirmaba como fallo
y podía guardar el texto inválido en el historial. Stdio valida la forma
del objeto y usa el motivo fijo `:invalid_jsonrpc` cuando falla la
validación. El SDK oficial también representa `error` como un objeto con
código y mensaje. La llamada directa de stdio conserva el mapa de un error
válido. HTTP devuelve su código. [Objeto de error JSON-RPC](https://www.jsonrpc.org/specification#error_object) [Tipos del SDK Python](https://github.com/modelcontextprotocol/python-sdk/blob/v1.27.0/src/mcp/types.py#L175-L203)

Un mensaje con `method` y `result` consumía la petición pendiente y el
rechazo auténtico del mismo bloque se perdía. Cada parte inicia peticiones
en su propio espacio de IDs. Atribuir el mensaje mixto por ID tendría el
mismo problema aunque se lo marcara inválido. Stdio lo ignora por presencia
de `method` y conserva disponible la petición para su respuesta. La regla
también cubre las notificaciones con campos de respuesta. [Mensajes MCP](https://modelcontextprotocol.io/specification/2025-06-18/basic#messages)

## Resultado MCP correlacionado que no se puede leer (2026-11-21)

Un servidor registró el efecto y devolvió un resultado con el ID de la
petición. El rechazo de su contenido producía un recibo durable `failed`.
El cliente ahora marca los errores de formato de resultado en el punto común
posterior a la validación HTTP y a la extracción de texto de ambos transportes.
La herramienta descubierta entrega un efecto incierto. La llamada directa
conserva el error de formato. Las pruebas distinguen JSON-RPC error y el
`isError: true` válido, que declara un error de ejecución. [Errores de herramientas MCP](https://modelcontextprotocol.io/specification/2025-11-25/server/tools#error-handling)

El marcador se origina al validar un resultado correlacionado. Clasificar
por nombre de error al invocar la herramienta perdería ese contexto si un
transporte volviera a usar el mismo motivo. Las excepciones inesperadas en
la proyección de resultados aún siguen la ruta genérica `:invalid_response`.

## Diagnósticos de ReqLLM fuera del resultado de ExAgent (2026-11-21)

Con ReqLLM 1.31.0, seis casos HTTP sobre TCP local confirmaron que el
resultado de ExAgent conserva el estado HTTP y `Retry-After` sin el cuerpo
ni las cabeceras. `Streaming.Failure.log/1` escribe esos datos en su aviso
y `Telemetry.exception_request/3` los incluye en el campo `error` incluso
con `payloads: :none`. El ajuste de nivel por módulo suprime el aviso para
toda la VM. Un filtro OTP puede excluir el módulo solo del handler que
exporta, manteniendo los avisos de otros handlers y de la aplicación.
[Log de ReqLLM 1.31.0](https://github.com/agentjido/req_llm/blob/v1.31.0/lib/req_llm/streaming/failure.ex#L46) ·
[Evento de excepción de ReqLLM 1.31.0](https://github.com/agentjido/req_llm/blob/v1.31.0/lib/req_llm/telemetry.ex#L471)

La aplicación es dueña de los handlers de Logger y de los suscriptores de
telemetría. Interceptarlos desde la librería también afectaría a peticiones
ReqLLM ajenas al agente. El bridge integrado limita lo que exporta al span
propio de ExAgent. Jido AI también sanea sus datos en la frontera de
exportación y OpenTelemetry recomienda categorías de error acotadas.
[Proyección de Jido AI](https://jido-ai.hexdocs.pm/Jido.AI.Observe.Sanitize.html) ·
[Convenciones de error de OpenTelemetry](https://opentelemetry.io/docs/specs/semconv/registry/attributes/error/)

## Estado del modelo y diagnóstico al fallar un adaptador (2026-11-21)

Un `RequestError` con un mapa en `model` reemplazaba el modelo vivo del
Server. El siguiente turno fallaba antes de llegar al adaptador. Un mapa
en `partial_response` ocultaba el error de proveedor, descartaba un cursor
válido y, en streaming, también perdía el texto provisional.

El núcleo conserva la causa y solo toma un struct como estado nuevo y
un `Response` como muestra parcial. La muestra malformada deja disponible
el texto recibido y el uso ya contabilizado. La comprobación se limita a
la forma externa, igual que en una respuesta satisfactoria. Hacerla en
`Model.request` convertiría una respuesta parcial malformada en ausencia de
respuesta antes de que Fallback decida si puede reintentar. Se aplica al
construir el resultado del run, después de esa decisión.

Jido AI separa el modelo del registro de peticiones del agente. LangGraph
aplica al estado las actualizaciones devueltas por cada nodo. Aquí basta
con preservar esa distinción entre el error de una petición y el estado
que ExAgent instalará para el siguiente turno. [Estado del agente en Jido AI](https://jido-ai.hexdocs.pm/Jido.AI.Agent.html#module-state-fields) ·
[Actualizaciones de estado en LangGraph](https://docs.langchain.com/oss/javascript/langgraph/thinking-in-langgraph)

## Presupuesto de una petición reservada antes del despacho (2026-11-21)

Dos ejecuciones hijas compartían un límite de ocho tokens. La primera ya
tenía una admisión cuando se detuvo en un callback de observabilidad. La
segunda elevó el uso compartido a nueve. La comprobación previa al envío
solo verificaba autoridad temporal y retención, así que la primera todavía
llegaba al modelo. Ahora el scope verifica también el presupuesto contra el
ledger vigente y devuelve el mismo error que al admitir una petición nueva.

La comprobación excluye el uso todavía vacío de la propia petición y conserva
su reserva. Volver a admitirla sumaría una petición y trataría la última
reserva válida como agotada. Reservar por anticipado tokens o coste requeriría
una estimación adicional y otra política. El control conserva la cobertura
parcial de la operación admitida si se detiene el despacho. El envío sigue
separado de la lectura del ledger. En un run durable, un intent confirmado
puede quedar sin outcome, igual que al vencer el plazo después del ACK.

Jido AI aplica cuotas rodantes al recibir señales de petición. Pydantic AI
comprueba el uso acumulado por paso y ofrece contar tokens antes de enviar en
algunos proveedores. Aquí basta con consultar los contadores ya compartidos
por los hijos del mismo run. [Cuotas de Jido AI](https://jido-ai.hexdocs.pm/plugins_and_actions_composition.html#quota-runtime-contract) ·
[Límites de Pydantic AI](https://pydantic.dev/docs/ai/api/pydantic-ai/usage/)

## Coste ya registrado al fallar un stream (2026-11-21)

Un hijo reportaba uso valorado en 11 céntimos bajo un presupuesto compartido
de 10. Al llegar el error sin otro informe, el core pasaba el uso de
`pending_response` otra vez al estimador. Si la tarifa del host había
cambiado a cero, el ancestro admitía otro despacho. El cierre sin muestra
nueva reutiliza el subtotal en el scope y deja su cobertura parcial. Si
el adaptador adjunta uso a `RequestError.partial_response`, el core lo
registra como una nueva muestra, también fuera de streaming.

Cachear por igualdad de cifras mezclaría informes distintos con la copia
diagnóstica de un informe anterior. Se usa el origen de la muestra y se
mantiene la precedencia del estimador sobre las muestras nuevas. El subtotal
sigue siendo una estimación y el coste completo queda desconocido.

Pydantic AI expone el uso acumulado de una respuesta mientras el stream
sigue activo. Jido AI separa el cierre de la entrega de eventos del checkpoint
que retiene el texto parcial. ExAgent separa el uso que ya entró en el
presupuesto del diagnóstico que devuelve al llamante al cerrar.
[Uso acumulado en Pydantic AI](https://pydantic.dev/docs/ai/api/models/base/#pydantic_ai.models.StreamedResponse.usage) ·
[Ciclo de streaming en Jido AI](https://jido-ai.hexdocs.pm/request_lifecycle_and_concurrency.html#request-event-streaming)

## Rechazo de preflight dentro de un Fallback anidado (2026-11-21)

Tras un HTTP 503, el siguiente candidato de un grupo rechazaba el historial
en preflight con un error que también llevaba 503. El grupo exterior aplicaba
su política de reintentos a ese rechazo y consultaba a su respaldo. Repetir la
clasificación por estado HTTP en cada grupo pierde el origen del error.
El resultado interno conserva si el error viene de preflight. La API pública
devuelve el mismo motivo y el estado de los candidatos que sí se despacharon.
Un error de proveedor sigue sujeto a la política configurada del grupo exterior.
Las pruebas cubren buffered y streaming con un despacho y el estado actualizado.

Jido.Exec distingue los errores de validación de los fallos transitorios.
Pydantic AI configura qué errores activan el respaldo y deja de buscar tras
entregar el primer evento de streaming. ExAgent mantiene su contrato de
preflight y sus políticas por grupo. [Ejecución en Jido](https://jido.run/docs/concepts/execution#retries) ·
[Fallback en Pydantic AI](https://pydantic.dev/docs/ai/api/models/fallback/)

## Estado de los candidatos tras un fallo en Fallback (2026-11-21)

Un adaptador con estado devolvía su cursor en `RequestError.model`. El Server
instalaba la hoja y el siguiente chat perdía los respaldos. Dentro de la misma
petición, el reintento volvía a usar el cursor anterior. El grupo conserva
el estado reportado de cada candidato y lo usa en reintentos y turnos
posteriores. Esto también compone los estados de grupos anidados.

Envolver solo el error terminal habría dejado los reintentos con estado
obsoleto. Un `RequestError` del grupo lleva un Fallback actualizado o nil.
El preflight valida sin adoptar estado. Un error de otro tipo mantiene su
forma y el core conserva el modelo con que inició la petición. El registro
de estado reportado sigue usando el contrato de modelos y codecs existente.

Jido AI distingue la vida del stream de la del checkpoint del agente.
Pydantic AI vuelve a ejecutar los hooks de petición en su siguiente intento.
En ExAgent, la decisión se limita a conservar el estado explícito que ya
entrega el contrato de errores. [Ciclo de peticiones de Jido AI](https://jido-ai.hexdocs.pm/request_lifecycle_and_concurrency.html#stream-sinks-and-durable-checkpoints) ·
[Hooks de Pydantic AI](https://pydantic.dev/docs/ai/core-concepts/hooks/)

Al integrarlo con Server, un respaldo con 20 KiB de estado hacía perder el
401 y `Retry-After` del primario en el diagnóstico acotado a 4 KiB. El core
adopta el modelo y deja su estado en `RunError.partial.model`. El error del
proveedor en `reason` lleva `model: nil` con cualquier tamaño. Una omisión
condicionada al tamaño habría dejado dos formas del mismo error. Las llamadas
directas a `Model` siguen entregando el estado en `RequestError.model`.
Se conservan el límite del diagnóstico y las reglas de retención del cuerpo
y del resultado parcial. Jido AI también define una frontera acotada para
proyectar los diagnósticos de transporte. [Sanitización en Jido AI](https://jido-ai.hexdocs.pm/Jido.AI.Observe.Sanitize.html)

## Cobertura de uso tras un fallo en Fallback (2026-11-21)

Un 504 seguido de una respuesta válida dejaba el uso como completo. En
buffered y streaming, un límite estricto de tokens permitía ejecutar la
herramienta con métricas de un solo despacho. Fallback conserva las cifras
conocidas y marca su cobertura como parcial cuando un intento anterior
despachado falla sin reporte. Los descartes de preflight no afectan a la
cobertura. Una admisión puede abarcar varios intentos del proveedor.

El estimador explícito puede valorar el subtotal cuando dispone de cifras
de entrada y salida. Los límites estimados tienen en cuenta esa cifra y un
límite estricto exige cobertura completa. Marcar el uso como parcial sin
permitir estimarlo habría quitado una comprobación existente del presupuesto.
El mapa de uso ya distingue subtotales y totales, así que la cobertura sigue
siendo portable a través de la persistencia y la telemetría.

Pydantic AI registra los intentos por separado e incluye el uso de respuestas
rechazadas cuando el proveedor lo comunica. Jido AI alimenta cuotas a partir
de señales de uso. Aquí la frontera es el despacho conocido con uso ausente,
que conserva abierta la estimación del coste total.
[Contabilidad de intentos en Pydantic AI](https://pydantic.dev/docs/ai/models/overview/#failed-attempts-and-usage) ·
[Cuotas de Jido AI](https://jido-ai.hexdocs.pm/plugins_and_actions_composition.html#quota-runtime-contract)

## Error de proveedor al agotar candidatos en Fallback (2026-11-21)

Un 503 se perdía si todos los candidatos restantes tenían un historial
incompatible. Un Fallback exterior recibía el mismatch y detenía su propia
selección aunque tuviera un respaldo compatible. Agotar los candidatos por
mismatch tiene el mismo resultado que agotar la lista tras el último intento.
Se devuelve el error del proveedor con su estado y `Retry-After`. Si ningún
candidato llegó a despacharse, se conserva el primer mismatch.

Pydantic AI agrupa errores de candidatos. En ExAgent, conservar un solo
`RequestError` mantiene el patrón de error existente y permite aplicar la
política de reintento del grupo exterior. [Fallback de Pydantic AI](https://pydantic.dev/docs/ai/api/models/fallback/)

## Validación previa de candidatos en Fallback (2026-11-21)

Un adaptador que rechazaba el historial todavía podía recibir la petición.
También se observó una continuación completada por un respaldo sin validador
tras un 503. Fallback comparte ahora la selección ordenada entre la admisión
durable y el despacho. Un mismatch de destino permite avanzar. Cualquier otro
error llega al llamante antes de pedirle una respuesta a ese candidato.

Antes de abrir o reclamar una continuación, Fallback comprueba que todas las
hojas declaran el callback. Un fallo transitorio puede activar después cualquier
respaldo. La comprobación previa de presencia evita descubrir esa carencia
después de crear el intento persistido y conserva la evaluación perezosa de
los callbacks de respaldo. Las peticiones ordinarias admiten hojas sin callback.
Los adaptadores que sí lo declaran deben devolver `:ok` para autorizar el despacho.

Jido valida los datos antes de ejecutar una acción. Pydantic AI define qué
fallos habilitan el cambio de proveedor con `fallback_on`. ExAgent aplica la
distinción a sus propios errores de historial y al registro durable.
[Contrato de Jido Action](https://jido-action.hexdocs.pm/3.0.0-beta.12/execution.html#run-to-completion) ·
[Fallback de Pydantic AI](https://pydantic.dev/docs/ai/api/models/fallback/)

## Plazo del run en el IO de ReqLLM (2026-11-21)

Acotar el timeout de inactividad al plazo restante permite que una respuesta
activa lo rebase. Los procesos que ya controlan el IO buffered y streaming
aplican el mínimo entre el plazo absoluto del run y el de la operación.
Reutilizan la propiedad del worker, la limpieza y la marca de tiempo de
finalización. El timeout de Finch para una petición completa se limita a HTTP/1.
[Código de Finch 0.24](https://github.com/sneako/finch/blob/v0.24.0/lib/finch.ex)

La separación entre plazos absolutos y esperas individuales aparece también en
los flujos anidados de Jido Action. [Contrato de ejecución](https://jido-action.hexdocs.pm/3.0.0-beta.12/execution.html)

El modelo conserva el error de timeout total. En el run, un fallo de petición
observado con su plazo vencido conserva `:deadline_exceeded`, también para
consumidores como Judge. Se conserva el uso y el texto parcial disponible.
La medida cubre el IO propiedad de ReqLLM. La limpieza y el código de la
aplicación tienen sus propios límites.

## Presupuesto al despachar herramientas de un lote (2026-11-21)

Un hijo puede agotar el presupuesto del árbol mientras otra herramienta del
mismo lote espera aprobación. La ruta ordinaria comprueba tras la autorización
la misma reserva que usa el escritor de continuaciones antes de admitir un
efecto. El lote conserva el contador reservado. Si falla la comprobación,
la llamada queda `:not_executed` y el error del run conserva la causa original.
Un rechazo de permisos sigue produciendo `:denied`.

Comprobar solo al reservar el lote deja que se despachen efectos con un exceso
ya conocido. La comprobación usa el estado contable al admitir el despacho.
En modo estricto, la falta de datos de una petición en vuelo también puede
bloquear una llamada pendiente. Otros trabajos ya despachados todavía pueden
incrementar el consumo y completar sus efectos. El contrato de ejecución de
Jido Action usa la misma distinción entre admisión y finalización.
[Contrato de ejecución](https://jido-action.hexdocs.pm/3.0.0-beta.12/execution.html)

## Presupuesto de un agente individual (2026-11-19)

La definición del agente fija sus límites de uso. Pasarlos como opción a
`run/3` o `resume/3` permitía ejecutar herramientas pese a un tope explícito
de cero. Ambas entradas rechazan ahora un valor distinto de `nil` antes de
consultar el Store. El host puede elegir una definición con el presupuesto de
esa invocación. Admitir un segundo presupuesto exigiría definir cómo combinar
los umbrales y la política de contabilidad con la autoridad persistida.
Las composiciones siguen admitiendo límites de árbol en `:root_options`.

Las opciones de ejecución y reanudación deben formar una lista de pares
con claves átomo. Una clave de texto como `"deadline"` permitía ejecutar una
herramienta tras el plazo indicado, incluso al reanudar un registro aprobado.
El host recibe `ArgumentError` antes de consultar el almacén o construir
el stream. Debe pasar las claves de configuración en su forma documentada.
En el Server, el llamante comprueba la forma de las opciones antes de enviar
la petición. Así se rechaza también un plazo con clave de texto antes de
reservar espacio en la cola.

El Server comprueba también el prompt de cada petición nueva después de aplicar
los límites de tamaño. Aceptar un prompt inválido podía ocupar la última plaza
de la cola o dejar bloqueada una conversación durable antes de crear su registro.
El rechazo en admisión devuelve al llamante el motivo del validador de prompts.
La reanudación usa el registro persistido y sigue su propio camino.

Al abrir una continuación individual o compuesta, el escritor se registra
síncronamente con el Server antes de la primera transición del Store. Si el
worker devuelve un `RunError` confirmado antes de ese registro y no hay
checkpoint pendiente, el Server conserva la conversación y su última referencia
confirmada. Un turno nuevo fallido deja el Server en `:idle` y se atiende la
cola. Una reanudación fallida lo deja en `:blocked` a la espera de recuperación
explícita. Consultar el Store después
del fallo podría confundir una confirmación tardía con una escritura ausente.
La caída del worker sigue la ruta de recuperación.

El evento terminal incluye el estado del Server y la revisión conocida al
terminar ese intento. Al cancelar, el Server aplica el resultado de la
cancelación antes de emitir el evento. La cola se atiende después, por lo que
una consulta posterior de salud puede corresponder al turno siguiente.

## Descripción de herramientas en scripts y releases (2026-11-19)

La descripción que el modelo usa para descubrir herramientas forma parte
de su definición en ejecución. Leerla desde el bloque de documentación
del BEAM en cada llamada a `tools/0` la perdía en scripts y releases que
eliminan ese bloque. Las macros capturan el `@doc` de la herramienta junto
al esquema. Los módulos compilados anteriormente siguen leyendo el BEAM
hasta su recompilación. Esta solución evita un caché global y su invalidación
al recargar un módulo.

## Guardas en funciones de herramienta (2026-11-19)

En una unión de tipos, un literal numérico negativo llega a la macro como
una expresión de signo menos. Tratar esa rama como desconocida permitía
cualquier argumento para `-1 | 0 | 1`. Al separar las ramas, la macro
reconoce el signo aplicado a un número literal. Así conserva el conjunto
de valores permitido sin evaluar expresiones del usuario.

Una herramienta con `when value in 1..5` ejecutaba el cuerpo para el valor
`6`, tanto en Elixir como desde el agente. La macro conserva ahora la guarda
en la cláusula que genera. Una guarda puede consultar el contexto del run,
por lo que inferir de ella un esquema estático perdería información. Quien
necesite que el modelo pueda corregir el valor antes de invocar la herramienta
puede declarar un rango entero literal como `value :: 1..5` o definir el
esquema con `Tool.new/1`. La macro traduce los extremos inclusivos escritos
en la anotación. Los rangos invertidos, con paso o con extremos calculados
conservan el esquema abierto. Si el esquema admite
el argumento y ninguna cláusula lo acepta, el run devuelve el error habitual
de ejecución de herramienta.

El tipo integrado `byte()` publica los mismos límites que `0..255`. Con el
esquema abierto anterior, un callback que construía `<<valor>>` podía recibir
`256` y devolver el byte cero como resultado correcto.

## Historial en evaluaciones concurrentes sin evaluadores (2026-11-18)

La entrega ordenada de resultados permite que otros casos terminen mientras
el primero sigue en curso. Reducir los resultados en el llamante retenía los
historiales de esos casos en la cola de entrega. Cada tarea sin evaluadores
envía ahora la salida y los campos del resultado que necesita el informe.
El llamante sigue construyendo el informe en orden de caso e intento. Los
evaluadores configurados reciben el resultado completo para puntuarlo.

## Identidad de habilidades con nombres Unicode (2026-11-19)

ExAgent rechazaba nombres como `技能` que acepta el validador de referencia
de Agent Skills, pero admitía un salto de línea final que podía confundirse
con el formato del catálogo. Al construir o importar una habilidad, su
identificador pasa a NFKC antes de validar los caracteres y medir el límite
de 64 puntos de código. El catálogo, el esquema de `load_skill` y el
historial usan ese mismo identificador. Los metadatos originales siguen
disponibles en `frontmatter`. Un struct construido a mano debe contener el
nombre ya normalizado. Si dos nombres se normalizan al mismo identificador,
el host debe darles nombres distintos. [Casos del validador de referencia](https://github.com/agentskills/agentskills/blob/main/skills-ref/tests/test_validator.py).

## Validación del cuerpo de una habilidad al importar (2026-11-19)

Una habilidad con metadatos válidos y un cuerpo en Latin-1 se anunciaba al
modelo y fallaba cuando este intentaba cargarla. Durante la importación, la
ruta bastaba para aceptar el contenido que acababa de leerse. Ahora el cuerpo
presente debe ser texto UTF-8, tanto en un archivo como en una definición
Elixir con ruta. El catálogo sigue guardando la ruta y cada carga lee las
instrucciones vigentes. Convertir el archivo a UTF-8 permite importarlo de
nuevo y se conserva el motivo de error existente, `:missing_content`.

## Cargas paralelas de habilidades en historiales importados (2026-11-18)

Una respuesta del modelo puede pedir dos habilidades y recibir un mensaje por
cada resultado. Vaciar todas las llamadas pendientes tras el primer mensaje
hacía desaparecer la segunda herramienta y sus instrucciones al compactar.
Ahora cada resultado consume su ID una vez, también cuando falla. Una
respuesta nueva o un mensaje de usuario descarta las cargas pendientes.
Así el importador conserva la agrupación original y la restauración usa el
texto que recibió el agente, incluso si el archivo ya cambió en disco.

## Evidencia de evaluadores para targets de función (2026-11-18)

Una función devolvía la respuesta correcta a una pregunta pero `judge` fallaba
al acceder a `:messages` y el motivo copiaba metadatos del resultado al
informe. El juez puede valorar tarea, respuesta y contenido esperado, con
una indicación explícita cuando falta el historial. Esto habilita la petición
al revisor configurado también en ese caso. Un historial presente de tipo
incorrecto da un fallo local. Para contar llamadas se exige la lista
`:new_messages` del intento, incluso si se esperan cero. Usar el historial
completo mezclaría llamadas de turnos anteriores.

El juez lee la tarea de la entrada original del caso. Al evaluar una función
que solo devuelve la salida, las partes con `type: :text` y `type: :file`
aparecían como dos imágenes. El juez ahora muestra el texto y el nombre
del archivo con ambas representaciones del tipo admitidas por el agente.
Basta reconocer el tipo al renderizar la tarea para evitar volver a
decodificar los adjuntos. Las imágenes siguen apareciendo como marcadores.

## Reintento cuando Ecto tampoco puede obtener el diagnóstico (2026-11-18)

Un tipo propio que lanzaba al convertir un valor JSON impedía al modelo
corregirlo. Al generar el diagnóstico, Ecto intentaba la misma conversión
y la segunda excepción terminaba el run. Si ese casteo falla, ExAgent
devuelve un error de validación genérico y aplica el presupuesto habitual
de reintentos. El mensaje omite los atributos porque una excepción de Ecto
puede incluir toda la entrada. Los errores de campo se conservan cuando
Ecto logra obtenerlos. El tipo propio puede dar un diagnóstico más preciso
devolviendo un error desde `cast/1`. [Contrato de Ecto.Type](https://hexdocs.pm/ecto/Ecto.Type.html#c:cast/1)

## Fechas y horas en salidas Ecto (2026-11-19)

El formato `:date` escrito literalmente en el esquema permitía a un
validador externo aceptar el 30 de febrero. Los campos de fecha y los
elementos de listas de fechas ahora anuncian `date`. Los instantes UTC
anuncian `date-time`, por lo que un consumidor que exija ese formato
espera una zona como `Z` o un desplazamiento. Las horas y fechas locales
se anuncian como cadenas para admitir el formato sin zona que usa Ecto.
El changeset sigue a cargo de la conversión y precisión. Las aplicaciones
que interpretaban los antiguos nombres literales deben actualizar ese
mapeo. [Formatos de fecha y hora de JSON Schema](https://json-schema.org/understanding-json-schema/reference/type#dates-and-times)

## Matrices y listas de objetos en salidas Ecto (2026-11-19)

En matrices, el esquema de `{:array, {:array, :integer}}` aceptaba una
fila plana que Ecto rechazaba. La reflexión aplica `items` por cada nivel
de lista y representa un elemento `:map` como objeto con claves libres.
Así una aplicación puede seguir usando su definición Ecto y recibir el
mismo struct. Los mapas con valores tipados requieren comprobar la
compatibilidad de `additionalProperties` con los proveedores estrictos.

## Listas de valores enumerados en salidas Ecto (2026-11-18)

Una lista con estados `[waiting: 0, done: 1]` anunciaba `items: %{}`. El
modelo podía devolver `[9]` cumpliendo el esquema y Ecto lo rechazaba.
Cada elemento anuncia ahora los mismos valores de almacenamiento que un enum
escalar. Las salidas que deban cumplir el esquema usan esos valores, por
ejemplo `[1]` para obtener `[:done]`. Los changesets conservan el casteo de
Ecto. [Tipos compuestos en Ecto.Enum](https://hexdocs.pm/ecto/Ecto.Enum.html)

## Casteo por defecto de salidas anidadas (2026-11-18)

El casteo por defecto y el rescate de un changeset que lanzaba pasaban
campos embebidos a `cast/4`, que Ecto rechaza. El run podía fallar incluso
al preparar la primera petición. El casteo por defecto usa `cast_embed/3`
para los hijos, con sus validaciones propias si las definen. Por defecto se
requiere cada objeto singular. Una colección admite omisión o lista vacía.
En el rescate conservamos el error del changeset y los errores de casteo de
campos escalares. Quien necesite exigir al menos un elemento puede definir
su changeset con `cast_embed(..., required: true)`.
La referencia comparable es la validación recursiva de modelos de Pydantic.
En Elixir el changeset de cada hijo decide qué valores acepta.
[Modelos anidados de Pydantic](https://docs.pydantic.dev/latest/concepts/models/#nested-models)

## Listas en parámetros de herramientas (2026-11-18)

Una herramienta que sumaba `list(integer())` recibía la cadena `"oops"` y
fallaba dentro de `Enum.sum/1`. Con `[integer()]` el modelo ya recibía un
error de argumentos y podía corregir la llamada. Ambas formas de typespec
derivan ahora el mismo esquema de array, también al anidarse. `list()`
acepta cualquier tipo de elemento. Una comprobación dentro de cada herramienta
dejaría al modelo sin la declaración del tipo. Quien acepte también escalares
puede declarar la unión correspondiente o usar `any()`. El esquema participa
en la huella de la herramienta. Para reanudar una continuación que guardó la
huella anterior, el host debe suministrar la definición original.
[Typespecs de Elixir](https://hexdocs.pm/elixir/1.18.4/typespecs.html#built-in-types)

Con `nonempty_list(pos_integer()) | nil`, la rama de lista abierta permitía
ejecutar la herramienta con `[]`, una cadena o `[0]`. Tanto `nonempty_list(T)`
como `[T, ...]` publican `minItems: 1` y derivan el esquema de cada elemento.
Sus formas sin tipo solo exigen un array con al menos un elemento.

Una herramienta con `order :: %{quantity: pos_integer(), sku: String.t()}`
llegaba a ejecutarse con cantidad cero y sin SKU. Los mapas literales no vacíos
con campos átomo distintos reutilizan la derivación de propiedades obligatorias.
Así el modelo ve los tipos y ExAgent comprueba los datos antes de la llamada.
Igual que en el objeto exterior, se admiten propiedades adicionales. Se conserva
la forma original de las claves en el callback. Las anotaciones de mapa con
claves dinámicas, repetidas o envueltas en `optional/1` o `required/1` mantienen
la proyección abierta. Para exigir otro contrato se puede usar `Tool.new/1`.
Pydantic AI también usa la firma de la función para derivar el esquema anunciado.
[Esquema de herramientas en Pydantic AI](https://pydantic.dev/docs/ai/tools-toolsets/tools/#tool-schema)

## Límites numéricos de los changesets (2026-11-18)

Un mínimo de 0 seguido de uno de 80 anunciaba 0 al modelo. La reflexión
combina las restricciones de enteros y floats para cada palabra clave de
JSON Schema. Una igualdad contribuye a ambos límites y una contradicción
sigue siendo insatisfacible. Un umbral `Decimal` se serializaba como cadena
y bloqueaba la preparación del esquema. Ahora lo comprueba Ecto y el mensaje
de reintento conserva el valor exacto del umbral como texto. Evitamos
convertirlo a float porque el redondeo podría cambiar qué valores se aceptan.

Al componer changesets también se acumulan las reglas sobre valores
enumerados. Dos listas de inclusión que solo coincidían en `ready`
anunciaban además `draft`, que agotaba los reintentos de un modelo que
elegía el primer valor ofrecido. El esquema ahora intersecta las listas
con el vocabulario del campo y reúne las exclusiones en `not.enum`.
Una intersección vacía se representa con `enum: []`. Un campo opcional
sigue admitiendo `null`. El changeset conserva sus reglas de validación.

## Metadatos de validadores propios de Ecto (2026-11-18)

`validate_change/4` admite un término como metadato. Un átomo propio hacía
fallar la generación del esquema antes de la primera petición. La reflexión
ahora reconoce las formas de las restricciones que sabe representar y deja
las demás al changeset. Así se conserva, por ejemplo, la longitud anunciada
en un campo que también tiene una regla local. Capturar toda excepción al
construir el esquema habría ocultado otros fallos de configuración. Las reglas
locales siguen ejecutándose al validar cada salida del modelo.

En un array, `validate_subset/3` con una lista de escalares compatibles
publica las alternativas en `items.enum`. Antes, un valor ajeno a la lista
pasaba la validación de la herramienta y Ecto solo indicaba que había una
entrada inválida. La proyección reutiliza la intersección de las inclusiones y
el vocabulario de los enums mapeados. Copiar un `Decimal` al esquema impedía
preparar la herramienta, por lo que los valores sin una proyección escalar
compatible y los enumerables como rangos quedan a cargo del changeset.

En `validate_inclusion/3` y `validate_exclusion/3` también se comprueba la
representación JSON de todas las opciones proyectadas. Antes, Jason convertía
un `Decimal` en una cadena dentro del enum de un campo numérico. Si alguna
opción no se puede representar, se omite la declaración entera: conservar
solo parte de una lista de inclusión podría impedir una respuesta válida.
Los objetos y arrays JSON válidos conservan su representación anterior.

Antes, un campo `{:map, type}` publicaba un esquema vacío que admitía incluso
escalares. Ahora anuncia un objeto a cualquier profundidad. Cuando el valor
tiene un esquema conocido, `additionalProperties` lo exige o permite `null`,
que Ecto acepta como valor de una clave. Los tipos sin proyección dejan los
valores abiertos.

## Errores de validación dentro de embeds Ecto (2026-11-18)

Un recibo con el nombre en blanco en su segunda línea producía un reintento
con `{"errors":[]}`. Ecto guardaba el error en el changeset del artículo.
`OutputSchema.validate/2` conserva el formato y el orden de los errores raíz
y añade los errores de los embeds inválidos con una ruta de campos e índices
desde el objeto raíz. Se recorren los embeds declarados para la salida. Un
changeset inválido sin diagnóstico visible produce un error genérico.
Convertir todas las relaciones en un árbol de errores habría cambiado la
forma de los errores existentes e incluido asociaciones ajenas a la salida.

## Sustituciones inequívocas en memoria (2026-11-18)

El comando `str_replace` exige un único fragmento coincidente. Al buscar
`---` en `----`, la búsqueda de coincidencias disjuntas encontraba solo la
primera y permitía la escritura. Si hay una sola coincidencia disjunta, ahora
se comprueba la ventana en la que puede acabar una segunda que solape la primera.
Dos posiciones bastan para rechazar la edición y pedir contexto al modelo.
El archivo y su versión se conservan. El diagnóstico de coincidencias
disjuntas mantiene su recuento y su límite de diez ubicaciones.

## Pausas visibles en evaluaciones (2026-11-18)

Una evaluación sin criterios daba un 100 % de aprobados aunque el agente se
hubiera detenido antes de ejecutar una herramienta. La pausa es un resultado
válido para quien evalúa permisos. Clasificarla siempre como error habría
impedido puntuarla. El informe conserva el estado conocido de cada intento y
cuenta las pausas de los targets que devolvieron éxito. La política de
aprobados sigue en manos de los evaluadores. Las suites que esperan salidas
finales pueden exigir además `paused_runs == 0`. Un informe histórico o un
target que omite el estado no permite deducir una pausa a partir de una salida
nula.

## Agente en segundo plano pendiente de aprobación (2026-11-18)

`Jobs.agent_tool/1` promete entregar la salida de un agente. Antes devolvía
éxito si el hijo se detenía por aprobación, aunque todavía no había salida.
Ahora el job termina como `:failed` con un mensaje que dirige al host a la
continuación pendiente. El host conserva el almacén y el identificador que
proporcionó en `:run_opts`. El mensaje usa texto fijo y omite el historial,
los argumentos y la referencia. Un estado adicional de job `:paused` daría
a entender que Jobs puede reanudarlo. La operación que el host puede
aprobar y reanudar es el run persistido.

La admisión y los constructores de herramientas de Jobs aplican la misma
validación de claves que `Jobs.start_link/1`. Una opción de plazo o notificación
mal escrita o duplicada se rechaza antes de admitir trabajo.

## Referencia ausente al reanudar un stream (2026-11-18)

Una aprobación parcial puede devolver `continuation: nil`. Al recibir ese
valor, `resume_stream/3` interpretaba la ausencia como una petición de empezar
un run y llegaba a ejecutar herramientas. Ahora cada punto de entrada elige
la operación al construir el stream. La enumeración sigue siendo perezosa.
Ambas formas de reanudar comprueban las claves de la referencia después de
validar la configuración y antes de leer el registro. Con configuración válida
una forma incompleta devuelve `:continuation_conflict`. Las referencias que
ya funcionaban conservan su formato. Una comprobación exclusiva para `nil`
en el stream habría dejado las referencias incompletas expuestas a excepciones.

## Identidad de conversación en LiveView (2026-11-18)

Un mismo namespace puede contener varias conversaciones. El host autentica
al usuario y selecciona la conversación. La receta compara su identificador
y namespace con los del Server resuelto antes de sus operaciones. Antes solo
contrastaba el namespace. `Server.health/1` añade `:agent_id` para comprobar
el par en la misma lectura. El host debe mantener estable la referencia al
proceso durante cada operación. La prueba usa dos conversaciones del mismo
namespace y comprueba el rechazo tanto al refrescar como al montar una vista.

## Checkpoint sin confirmar como resultado de una herramienta (2026-11-21)

Una herramienta de estado compartido devolvía `CheckpointError` después de
que la sesión aplicara la edición y el Store guardara el snapshot sin confirmar.
El retorno figuraba como `:failed` y su representación incluía el estado
privado. La invocación clasifica este resultado como `:unknown` y presenta
un texto fijo, incluso cuando la herramienta ya devuelve `{:unknown, error}`.
La causa acotada queda en `RunError` para el host. Una instrucción a cada autor
de herramienta habría dejado intacto el volcado del error. Los consumidores
que usaban `:failed` deben reconciliar el estado antes de decidir si repiten.
Las sondas del run ordinario y de la continuación comprueban que reintentar
el guardado conserva una sola mutación.

La pérdida de la respuesta de Session podía propagar el comando y la función de
cambio después de confirmar la escritura. La llamada de mutación devuelve
`{:error, :result_unconfirmed}` y el host puede consultar la revisión y el
estado restaurado. Un timeout mayor seguiría exponiendo el comando al morir
el proceso. El host pasa a manejar la tupla y conserva su guarda de versión.
Un `CheckpointError` sigue representando el guardado incierto que el dueño
vivo puede repetir con `checkpoint/1`. Los enlaces mantienen sus señales de
salida. La pérdida de respuesta también cubre un destinatario ausente o una
llamada al proceso propio. La sonda confirmó la modificación y la regresión
verifica que una referencia completada sigue consumida tras restaurar.

Jido.Pod permite reconciliar el runtime tras una mutación de topología parcial.
Temporal permite consultar el resultado por ID de Update. Session usa su
revisión y estado guardados como evidencia para el host.
[Mutaciones de Jido.Pod](https://jido.hexdocs.pm/pods.html#live-mutation) ·
[Updates de Temporal](https://docs.temporal.io/develop/python/workflows/message-passing#send-an-update)

Los resultados y entregas sin confirmar de Server y las admisiones sin
confirmar de Jobs comparten esa clasificación al salir de un callback.
Un chat interior terminó y ejecutó su efecto después de que una herramienta
exterior recibiera `:result_unconfirmed`. El registro exterior presentaba un
fallo confirmado. Exigir a cada host que tradujera el retorno a
`{:unknown, reason}` dejaba esa incoherencia en la composición directa.
El core conserva la causa y registra `:unknown`. Jobs añade la advertencia de
incertidumbre a su estado terminal `:failed` y conserva el ID de la admisión.
Se mantienen los rechazos explícitos. Ante la ausencia de un Server, la causa
pública sigue siendo conservadora. La migración consiste en tratar esos
retornos de herramienta como efectos que se deben reconciliar.

Jido distingue el timeout de espera del fallo del agente y Temporal permite
consultar el resultado de un Update aceptado. En ExAgent la distinción se
mantiene al propagar el resultado a través de un callback.
[Espera en Jido](https://jido.hexdocs.pm/await.html#timeout-handling) ·
[Espera de Updates en Temporal](https://github.com/temporalio/temporal/blob/main/docs/architecture/workflow-update.md#timeouts)

Las excepciones, los throws y las salidas inesperadas de herramientas
producen un retorno `:unknown` con texto fijo. Antes, inspeccionar la causa
copiaba datos de las dependencias al historial y al journal. El host
conserva la causa acotada y la herramienta puede aportar un diagnóstico
deliberado mediante un retorno explícito. Filtrar structs uno a uno
dejaría fuera los términos arbitrarios de throw y exit. La regresión
verifica la confidencialidad del historial y del registro, conserva el
estado de incertidumbre y comprueba una sola ejecución.

Una herramienta que envuelve un run hijo propaga `:unknown` si la historia
nueva retenida en su `RunError` contiene un retorno con ese estado. Un
rechazo explícito puede tener la misma causa que un efecto incierto. La
clasificación usa el estado del retorno y excluye el historial importado.
Conserva la causa y la contabilidad. Jobs añade un aviso a su diagnóstico
acotado cuando encuentra la misma evidencia. Si la retención impidió incluir
el retorno, el diagnóstico conserva la causa disponible. El host debe
comprobar el recibo antes de repetir. Composition con delegación durable
consulta su journal de efectos para la recuperación estructural.

Jido Action permite definir qué errores admiten reintento. Temporal recomienda
idempotencia para actividades que pueden reintentarse. ExAgent
conserva la evidencia que permite al operador decidir si repite el efecto.
[Reintentos en Jido Action](https://jido-action.hexdocs.pm/Jido.Exec.html#run/4) ·
[Idempotencia en Temporal](https://docs.temporal.io/activity-definition#idempotency)

Un fallo capturado en `before_tool_execute` produce un retorno `:not_executed`
con un mensaje fijo. Antes, inspeccionar la causa copiaba dependencias al
historial y al journal aunque la herramienta no se hubiera llamado. La
proyección se hace al construir ese retorno para conservar los diagnósticos
explícitos de las herramientas y el rechazo de cambios de identidad.
El host recibe la causa acotada en `RunError`. La regresión ordinaria y
durable comprueba el estado confirmado sin ejecución y el JSON del registro.

Los argumentos que modifica `before_tool_execute` conservan el reintento
correctivo si la decodificación o el esquema los rechazan. El retorno usa
un aviso fijo, pues el error del decodificador puede contener la entrada y
el del esquema puede contener valores y claves aportados por el hook.
Filtrar diagnósticos de ambos validadores dependería de sus mensajes internos.
El modelo conserva el detalle habitual cuando el hook devuelve los mismos
argumentos. Si agota los reintentos, el host recibe la causa acotada en
`RunError`. La regresión comprueba el siguiente request y el Store, y ejecuta
una sola vez la llamada con argumentos corregidos.

La retención mide la llamada efectiva antes de decodificar sus argumentos.
Antes se medía la misma llamada después de decodificar, de modo que un JSON
sobredimensionado y malformado consumía un reintento y podía acabar en éxito.
Aplicar el límite existente primero evita el parseo y registra `:not_executed`
sin reintento. Las composiciones nuevas conservan la razón `preparation_retention`
y el marcador de tamaño. La lectura de registros anteriores sigue admitiendo
`malformed_args`. La regresión contrasta ejecución directa, continuación y
composición sin actividad de herramienta ni una petición de corrección.

Los argumentos JSON crudos se decodifican como objetos ordenados para detectar
claves repetidas, incluidos escapes equivalentes, antes de construir mapas.
Antes, elegir un valor al construir el mapa podía diferir del valor elegido por
otro parser para la misma llamada. `ToolCall.args_as_map/1` devuelve el diagnóstico
`uniqueKeys` y la envoltura ReqLLM mantiene `:invalid_tool_arguments`. La
validación del mapa por sí sola llega después de perder las claves duplicadas.
Los adaptadores deben emitir una sola entrada por clave. OpenAI Chat en
ReqLLM 1.31 decodifica y vuelve a codificar los argumentos antes de entregarlos,
tanto en buffered como en streaming. ExAgent recibe solo el valor elegido
por ReqLLM. Las pruebas cubren una envoltura con los argumentos originales y una
continuación sin aprobación.

Una respuesta durable nueva o reconciliada comprueba los argumentos antes de
serializar y verifica que el JSON emitido tenga claves únicas. En la sonda,
el roundtrip descartaba claves en conflicto, convertía átomos en strings y
convertía fragmentos en mapas. La reanudación ejecutaba llamadas que la
validación original rechazaba. Comprobar solo las claves del JSON final habría
dejado pasar esas conversiones. El Writer devuelve `:invalid_checkpoint_response`
y conserva el intento sin confirmar. La reconciliación devuelve
`:invalid_model_reconciliation` sin actualizar el registro. Las claves átomo
únicas siguen siendo portables y el texto crudo de argumentos conserva su
ruta de corrección. Los productores de mapas deben usar valores JSON, por
ejemplo strings en lugar de átomos de aplicación.

Si un límite detiene un lote reanudado antes de ejecutar llamadas, el parcial
de `RunError` toma del frame los retornos confirmados. Solo marca
`:not_executed` las llamadas sin
resultado almacenado. Si el lote supera el límite del historial, el parcial
conserva el prefijo y la causa original. El Store conserva los recibos para
el operador. Omitir siempre los retornos habría descartado evidencia que cabe
en el parcial. La prueba cubre un lote mixto detenido por plazo o por pasos
y un retorno que no cabe en el historial, con los mismos recibos en el Store.

Un lote de agente en el último paso con `on_max_steps: :final` se rechaza
antes del claim, tras comprobar el scope y validar la configuración del modelo.
La revisión y el saldo activo quedan disponibles para reanudar con el agente
corregido. Reclamar y devolver el saldo habría añadido una segunda escritura
expuesta a perder el acuse. La prueba aprueba un lote con presupuesto activo,
comprueba el mismo registro tras el rechazo y ejecuta el efecto una sola vez
al corregir el límite. Con `:error` el lote ya admitido se ejecuta y el límite
se aplica al intentar el siguiente paso.

Al restaurar un catálogo, ExAgent comprueba los nombres de la lista del
agente antes de llamar a `:rehydrate_tools` y comprueba también la lista
devuelta. Indexar sin esa regla permitía que el último callback con el
mismo nombre y esquema determinara qué se ejecutaba en un lote aprobado.
Las huellas siguen validando definiciones y bindings. Comparar funciones cerradas
habría impedido reconstruir callbacks de forma legítima entre procesos.
La prueba con ETS cubre duplicados en ambas entradas, conserva la revisión
y el saldo y ejecuta una vez el callback esperado al corregir el catálogo.

La restauración comprueba también la aridad y los controles de cada
herramienta seleccionada, con la misma validación que usa una petición
nueva. Un callback inválido registraba un efecto incierto y un error de
aridad podía copiar las dependencias al journal. Un timeout inválido o
una concurrencia desconocida podían ejecutar con valores por defecto.
Validar al restaurar evita abrir ese intento. Sanear el error posterior
habría dejado el efecto incierto. La regresión cubre los cuatro fallos,
conserva el registro aprobado y comprueba que la referencia corregida
ejecuta una sola vez.

La preparación de herramientas declaradas comprueba sus nombres y esquemas
antes de abrir el Writer. Antes, un esquema inválido creaba un registro
reclamado y un nombre duplicado podía reemplazar una ejecución completada sin
llamar al modelo. Los validadores preparados pasan al loop en las herramientas
del agente. El Writer recibe el estado original para capturar el mismo frame
inicial. Reclamar y revertir habría exigido otra escritura con acuse incierto.
Las herramientas dinámicas se siguen validando después del hook que las
selecciona. En ETS, las pruebas conservan la ausencia del ID o el registro
completado y permiten volver a usar el ID tras corregir la definición.

## Diagnóstico de reserva de retornos de herramienta (2026-11-18)

Una herramienta rechazada con 2.048 bytes por payload y 8 MiB de historial
informaba que 6.694 bytes excedían esos 8 MiB. La admisión distingue ahora
el espacio de historial necesario para todo el lote de la reserva por retorno.
Si el lote no cabe se conserva la prioridad de `:history`. Si solo falla
la reserva individual se informa `:tool_return` con los bytes necesarios y
el límite efectivo. Antes de ejecutar, la reserva incluye el uso, la identidad
de la llamada y el marcador de omisión. La aplicación puede identificar qué
límite revisar incluso cuando se han ejecutado cero herramientas.

## Fragmentos de texto en el modelo de pruebas (2026-11-18)

La separación de palabras de `Models.Test` emitía capturas vacías después
de cada espacio. Una respuesta de 2.048 palabras superaba así el límite de
4.096 eventos del runtime. El modelo de pruebas ahora emite solo los
fragmentos con contenido y conserva los separadores originales. Los tests
que inspeccionan el número de callbacks deben contar esos fragmentos.
Elevar el límite habría cambiado el comportamiento de todos los adaptadores.

## Admisión de la identidad portable de Flow (2026-11-18)

Un flujo paralelo con 16 ramas podía construirse correctamente y fallar al
obtener su identidad, aunque las referencias de cada rama fueran válidas.
El límite de 65.536 bytes de JSON incluye la huella y se aplica al conjunto
de las ramas. `Flow.new/1` usa la validación existente de la identidad
persistida antes de devolver el flujo. Esto permite detectar el error al
cargar la configuración. Las aplicaciones afectadas pueden acortar sus
identificadores y versiones. Elevar el límite habría alterado el contrato
de almacenamiento. Se verifican el último byte admitido, el primero que
excede el límite y el rechazo de estructuras incompletas al calcular la identidad.

## Texto de diagnóstico de trabajos en segundo plano (2026-11-18)

Un trabajo que devolvía un error binario con un byte ajeno a UTF-8 quedaba
registrado como fallido, pero consultar `job_status` abortaba otro run al
codificar el resultado. `Jobs` sustituye las secuencias inválidas por `?`
antes de aplicar el límite de 2.048 bytes. Así conserva el texto legible que
sigue al primer byte inválido en los extremos del diagnóstico, incluso
cuando debe omitir la parte central. El mismo texto sirve a los consumidores de `wait/3`,
las herramientas y las notificaciones. El límite se aplica al texto retenido.
Las aplicaciones que necesitan los bytes originales pueden guardarlos en el
trabajo antes de devolver el error.

## Cobertura de puntuación en Eval (2026-11-18)

Dos ejecuciones del mismo caso devolvieron «B». Con «A» como respuesta
esperada, `equals` falló. Al quitar la expectativa se abstuvo y la tasa
de aprobados subió al 100 %. El contrato admite evaluadores condicionales.
El nuevo recuento `summary.all_skipped_runs` permite detectar en CI cada
intento exitoso en que todos los evaluadores configurados se abstuvieron.
La consola muestra el recuento positivo y lo reconstruye a partir de las
puntuaciones en informes anteriores. El recuento distingue un timeout de
evaluación, que puntúa cero, de una abstención, cuya puntuación es nula.
Un equipo puede exigir cobertura junto al umbral de aprobados sin tener
que cambiar la política de puntuación para todos los consumidores.

Si solo se abstiene el criterio obligatorio, otro evaluador puede puntuar el
intento y dejar ese recuento en cero. Cada entrada de `summary.evaluators`
expone en `:scored` el denominador real de su media y tasa de aprobados.
Así CI puede comprobar cobertura por nombre sin recorrer los resultados ni
cambiar el significado de una abstención. El campo es aditivo. Los informes
anteriores conservan las puntuaciones individuales en `results`.
La consola cuenta las abstenciones por nombre a partir de esas puntuaciones.
Así también muestra un criterio que se abstuvo en todos los intentos.

En `contains`, una celda en blanco aportaba un acierto a cualquier respuesta
porque toda cadena contiene la cadena vacía. El denominador incluye solo
los términos que conservan texto tras aplicar las opciones del evaluador.
Si todos quedan vacíos, se registra la misma abstención que con una lista
vacía. Así se pueden importar referencias opcionales y se conserva la búsqueda
de espacios literales con `trim: false`.

## Argumentos íntegros para aprobar una herramienta (2026-11-18)

La revisión humana de una continuación accede a los argumentos completos
mediante `ApprovalRequest.args`. La inspección ordinaria de esta solicitud
omite los argumentos para evitar copiarlos a un log al diagnosticar una
decisión. Conserva el nombre de herramienta y los identificadores que
permiten localizar la operación. El historial y el registro persistido
siguen conteniendo los argumentos originales.

`Judge.approver/1` podía recibir la decisión ALLOW sobre una vista recortada
de los argumentos y ejecutar la llamada completa. Ahora el juez recibe el
mismo objeto JSON que representa los argumentos de la herramienta, dentro
del límite existente de 8.192 bytes de JSON compacto. Un objeto mayor o un
valor que no puede representarse se deriva al callback `:escalate` con la
llamada original. Por defecto se deniega. El evento de veredicto con
`kind: :approval` registra `:error` cuando no se puede realizar la revisión.

Elevar el presupuesto solo desplazaría el punto en que el juez pierde
información. Las aplicaciones que necesitan autorizar cargas mayores pueden
revisarlas en `:escalate`. Se prueba el límite inclusivo a través de
`ExAgent.run/3`, contando por separado consultas al juez y ejecuciones.

## Admisión del intento tras validar el historial (2026-11-18)

La validación de un candidato puede agotar el plazo del run. Un respaldo
recibió su callback 16 ms después del vencimiento aunque el timeout de
recepción ya era cero. Ese timeout sólo regula la espera de una respuesta.
Fallback comprueba ahora el tiempo disponible en el punto de despacho
compartido por las dos modalidades de petición. Si ya hubo un intento,
devuelve su error causal. En un run que recibe un 503 del primario y agota
el presupuesto validando el respaldo, el resultado es
`{:model_request_failed, %RequestError{status: 503}}`. Sin intento previo
devuelve `RequestError` con razón `{:timeout, :total}`. La señal de
telemetría de reintento indica la decisión de probar otro intento. La
corrección evita iniciar esa operación y no requiere cambiar opciones.

## Texto de resultados y errores de Jobs (2026-11-18)

Un trabajo devolvió una rodaja de 200 bytes de un binario de 1 MiB. Su
resultado público cabía en el límite de 512 bytes, pero la rodaja seguía
referenciando el MiB completo en el almacén. Copiar sólo una cadena cuyo
respaldo sea mayor conserva el contenido y evita ese coste hasta que se
expulse el trabajo. La decisión se toma al finalizar, tanto para resultados
como para errores.

Los mensajes de `ModelRetry` directos o envueltos pasaban por otro camino
y podían superar la cota de los errores ordinarios. Ahora también se acortan
a 2.048 bytes y conservan ambos extremos. El texto de un fallo largo puede
llevar la marca de omisión. La API y el formato de los trabajos no requieren
migración.

## Estructura del historial persistido (2026-11-19)

El lector público de historiales comprueba la misma estructura que la
restauración de snapshots. Antes podía devolver `{:ok, [nil]}` y el
siguiente run fallaba al buscar los campos del mensaje. Cada entrada debe
ser una petición o una respuesta, con una lista de partes del rol
correspondiente; el uso de una respuesta puede estar ausente. La
comprobación reutiliza las reglas de snapshot después de decodificar.
Los escritores externos deben representar una lista vacía con `[]`.
Los argumentos y contenidos de herramienta pueden contener sus propios
objetos JSON, incluso con una clave `__type__`.

Las entradas públicas de run, reanudación y Server comprueban también la
estructura de `:message_history`. Una respuesta con una parte de usuario
permitía ejecutar herramientas, y una lista de mapas podía reemplazar la
conversación confirmada al caer el worker del Server. El llamante recibe un
`ArgumentError` de texto fijo antes de encolar trabajo. El host convierte el
JSON con `Message.from_json/1` y decide cómo gestionar un error de lectura.

## Resultados nulos de herramientas en historial persistido (2026-11-19)

Un lookup devolvía `nil`, pero tras guardar y cargar la conversación el siguiente
turno recibía el texto `"nil"`. El escritor de `ToolReturn` conserva el nulo como
JSON `null`; el marcador `payload_omitted` sigue indicando un recorte. Los
registros anteriores que contenían la cadena conservan sus bytes y sus huellas.
En un despliegue mixto, un lector antiguo puede leer el nulo y convertirlo en
texto al guardar otro checkpoint. Las huellas calculadas sobre ambos valores
también difieren. Para conservar el tipo, las ejecuciones que hayan escrito
el nuevo valor deben seguir con trabajadores actualizados. No hay información
para distinguir los dos valores en un historial escrito por la versión anterior.

El mismo escritor delega en Jason la representación de los átomos escalares.
Así, `:settled` se guarda como `"settled"`, igual que dentro de un mapa.
La cadena literal `":settled"` conserva el prefijo, también en los registros
antiguos. Dos versiones que calculen la huella desde el átomo en memoria
pueden obtener valores distintos. Ambas pueden releer las cadenas persistidas.

## Evidencia que cabe en la transcripción del juez (2026-11-18)

En un caso de evaluación el agente respondió 120 tras consultar un recibo.
Con 1.024 bytes disponibles, el juez recibió sólo 61 bytes de transcripción:
la pregunta, una marca de dos entradas omitidas y la respuesta. Se había
descartado el recibo entero al encontrar una entrada que excedía el saldo.
Ahora, si quedan al menos 256 bytes para esa entrada, se conservan sus dos
extremos y se indica el corte. En el mismo caso se entregaron 915 bytes,
incluidos el identificador inicial y el total final del recibo. Los saltos
entre entradas siguen contando sólo entradas completamente omitidas.

Tras aplicar los límites por entrada, el renderer comprueba si todas caben
con sus separadores de dos bytes. Si caben, las entrega íntegras en orden.
Esto evita perder evidencia en la reserva de 128 bytes para avisos de omisión
cuando la transcripción completa ya respeta el presupuesto.

Si la pregunta actual ocupa todo el presupuesto, reservarla íntegra impide
ver incluso un recibo de una línea. Al acortar una transcripción con actividad
posterior, el espacio reservado para la pregunta es como mínimo la mitad del
presupuesto y aumenta cuando esas entradas son breves. Esto conserva más de
la pregunta que un reparto fijo al 50 %. Las entradas anteriores a la pregunta
se consideran después de las más recientes.

Se usa el mismo criterio en las transcripciones del asesor y del validador
de salida. Aumentar el límite general habría aumentado el coste máximo de
consulta. La selección conserva el límite de bytes, el orden de los datos y
la pregunta actual. El consumidor no necesita cambiar la configuración. Un
resultado recortado sólo permite valorar los fragmentos que siguen visibles.

## Avisos por aparición de una respuesta (2026-11-18)

Un modelo puede devolver dos respuestas idénticas, incluso con la misma
llamada y sin timestamp. Usar la respuesta como clave única hizo que
`RepeatGuard` añadiera retrospectivamente el aviso «2 times» a la primera
llamada. Una clave basada en el ID de llamada tendría el mismo problema.
Se conserva un recuento por aparición. En el historial completo se asigna a
la llamada que lo alcanzó. Tras compactar, se alinean las apariciones más
recientes para respetar el sufijo retenido. Las copias extra de una
proyección personalizada carecen de correspondencia y se omite su aviso.
Este ajuste corrige el contenido de la petición sin migración de historiales.
Las pruebas comprueban las partes enviadas al modelo y la ausencia del aviso
en los mensajes canónicos. La nota sintética lleva `timestamp: nil` para que
su representación sea idéntica al reconstruir el prefijo.

## Esperas abandonadas de trabajos (2026-11-18)

Un cliente puede seguir vivo después de que expire su llamada a
`Jobs.wait/3`. Al reanudar el almacén tras esa expiración, el resultado
quedaba consultable pero se perdía el aviso al modelo. Una espera local
envía su plazo monotónico, incluida la holgura de cinco segundos de la
llamada. Al alcanzar ese plazo, el almacén retira la espera y el trabajo
sigue siendo elegible para notificación. La comparación es local y carece
de acuse de consumo. Una prueba entre nodos mostró que notificar por defecto
a un cliente remoto duplicaría la entrega incluso con un almacén sano.
Para conservar el contrato de 2.3.0, las esperas remotas y las registradas
por versiones anteriores mantienen la decisión basada en el monitor y la
vida del cliente. El mensaje entre nodos conserva el formato anterior.

Tras cancelar un cliente de `Jobs.wait/3`, el almacén conservaba la entrada
y su temporizador durante los 60 segundos restantes de la espera. Además,
una espera remota contaba como entregada incluso después de perder el nodo.
El supervisor sigue siendo dueño del trabajo cuando desaparece un cliente.
Cada espera bloqueada se vincula ahora al proceso cliente con un monitor.
El patrón también aparece en Jido, donde un agente monitoriza a los consumidores
que se adjuntan a él. [Jido.AgentServer.attach/2](https://hexdocs.pm/jido/Jido.AgentServer.html#attach/2)

La etiqueta del monitor identifica el trabajo y evita recorrer los demás al
recibir una baja. El monitor y el temporizador se retiran al vencer la espera
o finalizar el trabajo. Los registros previos a la actualización conservan
su formato hasta su vencimiento o respuesta. Una aplicación que ya usa
`wait/3` puede seguir haciéndolo sin migración. Para una carrera con una
desconexión, la decisión de notificar depende del estado observado en el
almacén. El protocolo de espera carece de acuse de consumo por el cliente.
[Monitores en Erlang/OTP 25](https://www.erlang.org/docs/25/man/erlang.html#monitor-3)

## Identidad de las métricas de evaluación (2026-11-18)

Dos criterios `Eval.matches/2` aplicados a una sola respuesta obtuvieron
1 y 0. El resumen agrupó ambos bajo el nombre predeterminado `matches`
y presentó un 50 %. El caso falló correctamente, pero el resumen perdió la
distinción entre los criterios. LangSmith también identifica cada métrica
de un evaluador mediante una clave. [Evaluadores de LangSmith](https://docs.langchain.com/langsmith/code-evaluator-sdk)

En 2.x se emite un aviso antes de ejecutar casos cuando un nombre está
repetido. Rechazar en ese punto una configuración antes válida rompería la
compatibilidad. Añadir identificadores automáticos dependientes del orden
haría más difícil comparar ejecuciones. Cada criterio ya acepta un nombre
explícito y estable. La próxima versión mayor podrá exigir unicidad al
retirar la agrupación de criterios distintos en las evaluaciones nuevas.
Los informes anteriores se siguen leyendo con sus propias métricas.

## Reintentos ante un fallo HTTP de streaming (2026-11-18)

El 19 de noviembre se comprobó también el transporte. En dos servidores
locales, cerrar el socket o agotar la espera del primer evento dejaba el
respaldo sin usar incluso con `retry_transport: true`. ReqLLM conserva la
causa en `API.Stream`: un `Finch.TransportError` directo o el átomo
`:timeout` al esperar el evento. Ambos se proyectan en el campo público
`transport`. Un timeout describe la espera del consumidor, que también puede
vencer después de recibir texto. La decisión de repetir sigue en Fallback,
que sabe si entregó algún evento. Interpretar el texto del proveedor podría
convertir un error de aplicación en una petición facturable. Pydantic AI
también usa la primera emisión para decidir si puede cambiar de modelo.
[Contrato de FallbackModel](https://pydantic.dev/docs/ai/api/models/fallback/)

Un servidor HTTP local devolvió 429 y pidió esperar 60 segundos. En
streaming, ReqLLM 1.30 conservó ambos datos en la causa tipada
`API.Stream{cause: %API.Request{}}`. ExAgent descartaba el estado al leer el
envoltorio. Un agente con respaldo terminaba la ejecución sin probarlo.
En la ruta buffered de OpenAI chat el estado sí llegó, pero se perdió la
cabecera. Con backoff cero se observaron dos intentos en 59 ms.

La corrección reconoce únicamente el error de streaming con causa HTTP
directa, estado 400–599 y sin otra causa anidada. El consumidor recibe
`RequestError.status` y, cuando está disponible, `retry_after_ms`. La espera
se obtiene de una única cabecera en segundos decimales o fecha IMF-fixdate.
Se descartan valores ambiguos y fechas pasadas. La proyección entrega sólo
la demora normalizada. El código usa las APIs del backend stock. Capturar
la cabecera en buffered mediante plugins de Req habría introducido una
dependencia de una extensión experimental y sin documentar en cada petición.

Antes de la primera emisión, Fallback combina el mínimo del proveedor con su
backoff y jitter. Recortar el mínimo al techo configurado enviaría otro POST
antes de lo solicitado. Si la espera excede el techo o agotaría el plazo,
se salta al siguiente candidato. Esta regla también cubre el backoff local
cuando falta la cabecera. Ante un 503, la ausencia del dato hacía fallar la
petición mientras que un mínimo explícito de cero permitía al respaldo
responder dentro del mismo plazo. Con un respaldo configurado puede haber
una petición facturable adicional. Cada respaldo puede usar otra cuota.
Pydantic AI también distingue entre la política del transporte y la del
modelo. ExAgent mantiene los reintentos internos del backend desactivados.
[RFC 9110 §10.2.3](https://www.rfc-editor.org/rfc/rfc9110.html#section-10.2.3)
y [reintentos de Pydantic AI](https://pydantic.dev/docs/ai/core-concepts/retries/).

El campo es aditivo y corresponde a una versión menor. Consumidores que
clasificaban todos los errores de streaming como `status: nil` deben admitir
el estado HTTP. Usar Fallback puede generar peticiones adicionales antes de
la primera emisión y un gateway puede haber facturado la petición original.
La aplicación puede ajustar `retry_statuses` o seleccionar respaldos con
cuotas independientes. La verificación usa un servidor local y cuenta los
POST durante un 429 con respaldo, un 503 recuperable y una respuesta que
se corta después del primer fragmento.

## Confirmación del alta de trabajos en segundo plano (2026-11-18)

Se suspendió el proceso `Jobs` antes de una petición de alta y se dejó
transcurrir el timeout normal. La herramienta devolvió `not_started` y
aconsejó reintentar. Al reanudar el proceso, el trabajo original ejecutó
su efecto. El timeout de una llamada OTP limita la espera del llamante.
[Contrato de llamadas a GenServer](https://hexdocs.pm/elixir/GenServer.html#call/3)

Claude Opus 5.5 validó la propuesta antes de implementarla. Elevar el timeout
dejaría abierta la misma carrera, y comunicar incertidumbre sin ID impediría
consultar el resultado. El cliente ahora asigna el ID antes del envío. Un
rechazo confirmado sigue siendo definitivo; la ausencia local sólo se declara
si se observa antes de enviar. Si el proceso de la herramienta sigue vivo
al terminar la llamada al almacén con un error después del envío, devuelve
`unknown` y el ID para consultar. Si vence antes el plazo de la propia
herramienta, el alta puede seguir encolada aunque el modelo carezca del ID.
La respuesta con ID cubre también la muerte del receptor
después de recibir la petición. El registro sigue siendo volátil y los IDs no
son una clave pública de idempotencia. La API directa conserva su firma y sus
salidas. La migración para consumidores que interpretan el mensaje de tool es
tratar el nuevo estado como pendiente de verificación. El store acepta además
el mensaje de alta anterior para clientes antiguos o llamadas ya encoladas;
esta compatibilidad del protocolo interno se puede retirar en una major que
requiera actualizar clientes y store juntos.

Se verifica el alta tardía a través de `ExAgent.run/3`: mismo ID en resultado,
consulta y notificación, un efecto. También se comprueban rechazo tardío por
capacidad, rechazo confirmado, store detenido y colisión de un ID retenido.

### Historial retenido mientras un trabajo espera

La notificación ya entregaba un contexto sin mensajes, pero la copia se
construía al invocar el callback. Su clausura, guardada en el proceso Jobs,
conservaba toda la conversación hasta entonces. La revisión previa con Claude
avaló crear la copia antes de guardar la función. La tool de un argumento
también se prepara sin capturar un contexto que su firma no acepta. Reducir
todo el contexto a unos pocos identificadores habría eliminado dependencias
y metadatos que consumen los callbacks existentes. La aplicación sigue
controlando lo que captura en sus propias funciones y en `deps`.

## Volumen de datos en la consulta PostgreSQL por ámbito (2026-11-18)

Al recorrer la cola de un ámbito, el adaptador pedía `key, data` para todas
las filas de la página y sólo después descartaba las ajenas. Con ocho snapshots
ajenos de 128 KiB de metadatos, el Repo recibió 1.054.096 bytes de cuerpos
que la aplicación nunca utilizó. La consulta ahora selecciona el cuerpo con
una expresión SQL condicional basada en el prefijo de la identidad canónica v1.
La comparación literal conserva el significado de los caracteres de la clave.
El código Elixir sigue comprobando la identidad completa antes de validar
el registro. Esta proyección aprovecha la evaluación condicional de PostgreSQL.
[Expresiones condicionales en PostgreSQL](https://www.postgresql.org/docs/current/functions-conditional.html)

Un filtro en `WHERE` cambiaría qué filas cuentan para el límite. Una lectura
de claves seguida de otra consulta de cuerpos añadiría un viaje al servidor y
dos puntos de lectura. La proyección elegida conserva el cursor, el orden y la
semántica de páginas vacías con una sola sentencia. No requiere migración ni
índice nuevo. La prueba mide bytes de campos de datos devueltos por el Repo;
las claves y la sobrecarga del protocolo siguen presentes. No es una medida
de latencia ni de lecturas de disco.

La revisión previa de producto con Claude Opus 5.5 recomendó aceptar el
prototipo con prioridad baja-media si conservaba cada página física y fallaba
ante un cuerpo SQL nulo para una clave propia. La prueba SQL compara las
páginas y cursores con el SELECT anterior en la misma transacción. Las pruebas
de contrato inyectan una fila propia con NULL y comprueban el error. El
prefijo se deriva en RuntimeIdentity y se comprueba sobre claves canónicas
con escapes, Unicode, distinta longitud y ámbitos con nombres parecidos.

## Cobertura del consumo en evaluaciones (2026-11-18)

Un target sin contabilidad devolvía `nil` por dimensión, pero el informe de
CI mostraba cero tokens consumidos. También podía ocultar que sólo parte del
consumo de un stream se había observado. OpenAI documenta que la interrupción
de un stream puede impedir recibir el último bloque con sus totales.
[Referencia de Chat Completions](https://developers.openai.com/api/reference/resources/chat/subresources/completions/methods/create)

Cada resultado conserva ahora la cobertura de entrada y salida. Los valores
numéricos de una ejecución que el host marca parcial se tratan como subtotales.
El resumen combina las coberturas por dimensión y el texto de CI indica
datos ausentes o parciales. Sustituir por nil los contadores existentes habría
roto cálculos que dependen del subtotal. La adopción consiste en consultar la
cobertura junto a esos campos; no cambia el cálculo monetario. Al formatear
informes antiguos, un valor numérico retenido tiene cobertura conservadora,
pues su resultado carece del indicador original. Las pruebas incluyen datos
ausentes de un modelo determinista ejecutado con la API pública, cero explícito,
timeout, error con progreso, mezcla de dimensiones e informes anteriores.

## Comparar el rendimiento de dos evaluaciones con cambios de cobertura (2026-11-18)

Con el mismo agente, retirar el único fallo de dos casos elevaba el delta
global a +0,5. El informe enumeraba la baja pero el consumidor tenía que
recalcular la diferencia entre los casos comparables. LangSmith permite
comparar experimentos por ejemplo en un dataset común. En ExAgent reutilizamos
las tasas por nombre de caso que ya guarda cada informe. Se exponen el número
de casos compartidos y la media de sus diferencias, incluyendo aquellos sin
cambios. Así cada caso pesa igual aunque los experimentos tengan distinto
número de intentos. Sin coincidencias, la diferencia vale `nil`. Sustituir el
delta global cambiaría la semántica de los consumidores publicados. La nueva
lectura es aditiva y también funciona con informes 2.3.0. El consumidor decide
qué nombres identifican casos equivalentes y qué caída tolera; las mediciones
no establecen significación estadística. Las pruebas ejercitan eliminación de
casos, suites disjuntas y variación entre intentos mediante la API pública.
[Comparación de experimentos en LangSmith](https://docs.langchain.com/langsmith/compare-experiment-results)

## Descubrir ejecuciones persistidas (2026-11-18)

Una aplicación que conoce un ID ya puede inspeccionar y decidir sus solicitudes.
Una bandeja de revisión o un operador que vuelve tras un reinicio necesitaba
recorrer registros completos e interpretar los estados internos. La consulta
de ejecuciones de [Temporal](https://docs.temporal.io/visibility) y la
inspección de procesos de [Jido Live Dashboard](https://jido.run/ecosystem/jido_live_dashboard)
ilustran necesidades relacionadas. Para ExAgent elegimos una consulta de datos
persistidos que también funciona con el proceso original detenido. Reutiliza la
página validada de la Store y el mismo cálculo de estado que la consulta por ID.
Un índice secundario requeriría mantenerlo consistente al restaurar o avanzar
registros. `list_runs/2` evita ese coste mientras baste examinar una página
física por llamada. El filtro se aplica después de la lectura; un ámbito poco
frecuente puede exigir muchas páginas. El cursor es privado del host. La
proyección devuelve identificadores y contadores y deja la autorización y las
decisiones en las APIs existentes. Adopción opcional, sin migración de registros
ni callbacks nuevos para Stores. Las pruebas recorren páginas con varios ámbitos
y comprueban el paso de pendiente a denegado.

## Revisión de herramientas desde una aplicación (2026-11-18)

Las recetas de composición reconstruían la identidad de la aprobación y la
referencia de reanudación a partir del formato persistido. Introducimos una
proyección de lectura para que el consumidor pueda presentar herramienta y
argumentos y devolver esa misma solicitud al decidir. Cada lectura crea una
identidad de operación que la vista conserva al reintentar. Se reutilizan el
autorizador, los recibos y la transición atómica existentes. La revisión
compartida impide aplicar una vista obsoleta tras decidir otra solicitud.
Decidir y ejecutar permanecen como acciones distintas para poder encolar el
trabajo de forma transaccional. Un helper sólo en la receta habría duplicado
la misma lógica en cada consumidor. La adopción es opcional, sin migración
de datos. Las regresiones cubren denegación, decisión parcial, conflicto y
reintento. La demo ejercita el reinicio en espera con PostgreSQL y Oban.
La petición explícita de revisión tiene un precedente en la
[suspensión de Jido Composer](https://hexdocs.pm/jido_composer/orchestrators.html#handling-suspension).
En ExAgent el dato presentado al revisor queda vinculado a la revisión
persistida. Repetir una decisión anterior sólo puede devolver referencia si
su recibo corresponde todavía a la revisión vigente.

## Refresh de dependencias para 2.2.4 (2026-11-16)

**Problema y beneficio:** el usuario solicita actualizar las dependencias y
adaptar ExAgent cuando cambien sus fronteras de integración. ReqLLM 1.30 migra
su runtime interno de peticiones y exige el catálogo de noviembre, Zoi 0.19 y
JSV corregido. JSV < 0.26.2 permite eludir schemas al agotar el presupuesto de
regex; Ecto < 3.14.3 permite crecimiento ilimitado de caché en ciertas consultas.
Se exige `req_llm ~> 1.30.0`, `jsv ~> 0.27.0` y
`ecto ~> 3.14 and >= 3.14.3` en el manifiesto publicado, además del lock.

**Decisión y alternativas:** usar las versiones stock estables y sus APIs
públicas existentes. No se adopta el runtime privado nuevo de ReqLLM ni se
cambia a `JSV.valid?/2`: necesitamos los errores de `JSV.validate/3` y conservar
la validación sin casts. La extensión de vocabulario existente no accede a los
campos internos que JSV 0.27 reorganiza. Los cambios upstream no requieren
modificar el runtime de ExAgent. Actualizar sólo el lock no excluiría versiones
vulnerables en aplicaciones consumidoras. No se fuerzan gproc 1.3 ni IDNA 8,
incompatibles con los requisitos stock de sus padres.

**Impacto observable:** el agotamiento de una regex produce rechazo
`indeterminate_pattern` antes de efectos, incluso bajo `not`/`anyOf` o
`patternProperties`. Se conserva la forma pública de errores y el contrato de
longitudes Unicode, unicidad numérica y formatos como anotaciones. La caché
vulnerable de Ecto no forma parte del SQL parametrizado del store. LLMDB
2026.11.2 añade 434 IDs, retira 258 y modifica metadata de 1.802 IDs respecto
de 2026.10.7. Es un cambio de catálogo externo, no una nueva cualificación de
transporte. Firmas, eventos, formatos persistidos y bindings no cambian.

**Migración y verificación:** actualizar el lock de la aplicación junto con
ReqLLM/JSV/Ecto y sus transitivas; reescribir patrones con backtracking
patológico y revisar IDs/precios/límites/capabilities antes de reanudar trabajo.
Se conservan las specs explícitas y los rechazos de continuación incompatible;
no se reescriben aprobaciones. Una regresión en ambos dialectos comprueba cero
efectos para regex indeterminadas y controles positivos. Focales HTTP/SSE stock,
schemas, timeout, fallback y observabilidad, seguidas de la rutina offline y
consumidores TAR, se registran en [dependencias](../development/dependencies.md).
Tras verificar el refresh, el usuario solicita publicar un patch nuevo: se
prepara 2.2.4 mediante el flujo main/tag/release GitHub → Hex. El delta posterior
de versión/prosa se verifica sin repetir la suite completa de fuentes idénticas.
No se modifica ninguna aplicación consumidora existente.

## Refresh de dependencias para 2.2.3 (2026-10-28)

**Problema y beneficio:** el usuario solicita actualizar todas las dependencias
y publicar un patch con las adaptaciones necesarias. La consulta de los 45
paquetes reales de Hex (incluidos los alias `ts_chatterbox` y `hpack_erl`)
encuentra dos actualizaciones compatibles: LLMDB 2026.10.7 y Splode 0.3.3.
Se actualiza el lock mediante el resolver oficial, conservando ReqLLM 1.29.0,
Elixir `~> 1.18` y todos los requisitos públicos existentes.

**Impacto:** el snapshot stock añade 609 IDs, retira 501 y cambia metadata de
4.674 IDs conservados respecto de 2026.10.6. El catálogo es una fuente mutable,
no una garantía de transporte ni de disponibilidad del proveedor. Se mantienen
las specs explícitas, la admisión de perfiles y el binding de continuación.
Splode corrige la conversión de claves de variables al deserializar errores;
ExAgent no utiliza ese decoder y conserva su propia proyección de errores.
Las 76 pruebas focales no requieren adaptar fuentes runtime ni contratos.

**Alternativas:** congelar el catálogo impediría el refresh solicitado y no
fijaría el lock de aplicaciones consumidoras. Añadir dependencias directas sólo
para fijar dos transitivas duplicaría la responsabilidad del backend sin una
necesidad de integración. No se fuerzan Zoi 0.19 o gproc 1.3: sus padres stock
siguen requiriendo `~> 0.18.11` y `~> 1.2.0`, respectivamente.

**Migración y verificación:** las aplicaciones ejecutan
`mix deps.update exagent llm_db splode` y revisan IDs/precios/límites/capabilities,
o mantienen specs explícitas con datos verificados. No se reescriben snapshots
ni aprobaciones para sortear un mismatch. La versión patch no altera el contrato
de ExAgent. La rutina offline y consumidores mínimos instalados en 1.18/1.20
verifican la integración; los resultados se registran en
[dependencias](../development/dependencies.md), separados de servicios reales.

## Dependencias de seguridad y catálogo para 2.2.2 (2026-10-23)

**Problema demostrado:** ReqLLM 1.28 está afectado por
[GHSA-6vww-5m28-f26v](https://github.com/agentjido/req_llm/security/advisories/GHSA-6vww-5m28-f26v)
en su transporte WebSocket. ExAgent utiliza HTTP/Finch, fuera del alcance del
advisory, pero distribuye la dependencia. La primera versión reparada, 1.29,
requiere LLMDB >= 2026.10.4 y ya no admite conservar el catálogo 2026.10.3.

**Decisión y beneficio:** elevar el mínimo publicado a `req_llm ~> 1.29.0` y
actualizar el lock a LLMDB 2026.10.6. El consumidor recibe una versión reparada
incluso sin nuestro lock. Se conserva el backend stock, los reintentos desactivados
en el adaptador, la autenticación explícita y los gates de envelope/continuación.
Actualizar también el bundle test-only TLS 1.36; no forzar Zoi/gproc incompatibles.

ReqLLM 1.29 mezcla defaults `provider_options` de configuración y `model.extra`
después de validar los valores de instancia. Esos defaults podrían alterar una
ruta sin cambiar su binding persistido. Se rechazan antes de IO/preflight/binding
con `{:unsupported_options, :provider_defaults}`; la migración usa las opciones
explícitas ya admitidas. No se filtra silenciosamente un default ni se incorporan
opciones nuevas fuera del contrato. Las claves atom/string y los valores vacíos
se verifican sin reflejar configuración sensible. El oráculo stock de JSON en
streaming se adapta a Text más `response.object`, conservando las guardas de
validación/reasoning/refusal y el cierre del recurso.

**Alternativas:** conservar ReqLLM 1.28 mantendría la dependencia vulnerable;
no existe backport 1.28.1. Fijar LLMDB 10.4 no evita los retiros de catálogo.
Vendorizar modelos viejos o inferir precios/capabilities crearía metadata sin
garantías y contradice el backend oficial único. No se añade esa segunda fuente.

**Impacto y migración:** se mantiene la API y el mínimo Elixir. El catálogo es
externo y mutable: 10.6 retira 57 IDs y añade 499 frente a 10.3. Las apps revisan
IDs y metadata, o usan el contrato existente de specs explícitas con hechos
verificados del proveedor. No se reescriben aprobaciones, historiales ni
fingerprints para permitir una reanudación incompatible. Es un patch de seguridad
y correcciones; no se añaden nuevas capacidades públicas de proveedores.

**Verificación:** focales del adaptador, HTTP/SSE stock, schemas, costes,
fallback y resolución explícita, seguidas de la rutina offline, docs/TAR y
consumidores instalados. Los resultados finales se registran en
[dependencias](../development/dependencies.md). El pin del runner live pasa a
1.29 para futuras olas; modificarlo no acredita una nueva prueba pagada.

## Correcciones de la revisión de runtime y modelos (2026-10-23)

**Problemas demostrados:** el registro global del owner ETS impide iniciar
ExAgent en un segundo nodo conectado; Fallback acepta el historial válido de un
modelo de respaldo en preflight pero intenta ejecutar el primario incompatible;
un `Ecto.Enum` con `values: [pending: 0, done: 1]` anuncia strings que el
changeset rechaza, agotando reintentos aunque el modelo cumpla el esquema.

**Decisión y beneficio general:**

- Registrar el owner ETS localmente con el nombre de la tabla y verificar ese
  registro contra el owner real y el tipo de tabla antes de conceder operaciones
  atómicas. Cada nodo conserva sus propios datos y puede arrancar o conectarse
  después. Los tids ajenos siguen siendo snapshot-only. No añadir otro registro
  ni distribuir un almacén que es explícitamente local y efímero.
- Fallback consulta el preflight opcional al alcanzar cada candidato y omite
  únicamente `:continuation_target_mismatch` sin status HTTP, transporte ni
  respuesta parcial. Sync y stream comparten esa selección. No se habilita
  `foreign_history: :portable`, no se transforma el historial y los errores de
  configuración no se convierten en reintentos. Se conserva el orden de modelos,
  los contadores y el binding de continuación.
- Reflejar el vocabulario de almacenamiento de `Ecto.Enum` con su tipo real:
  números enteros o strings, y traducir las restricciones de inclusión/exclusión
  al mismo vocabulario. Los valores anunciados se convierten a los miembros
  correctos mediante el changeset real, también con mappings de texto cruzados.

**Alternativas descartadas:** añadir el nodo a una clave global mantendría
coordinación distribuida innecesaria para ETS. Eliminar el almacén automático
cambiaría el default de la aplicación. En Fallback, omitir cualquier error
ocultaría configuración inválida; validar todos los backups antes de pedir al
primario afectaría candidatos que no se usan, y recordar sólo el último modelo
no resuelve la restauración. Para enums, convertir siempre los nombres a texto
rompe mappings válidos como `[foo: "bar", bar: "baz"]`: Ecto da prioridad al
valor almacenado, de modo que `"bar"` significa `:foo`. Mantener valores y tipos
evita esa ambigüedad y conserva los mappings string existentes.

**Impacto y migración:** correcciones registradas en Unreleased, sin bump ni
publicación. No cambian firmas, snapshots ni el formato de continuación. El
registro del proceso ETS es interno y se aplica al arrancar el owner; no se
ofrece una migración en caliente de tablas efímeras. Fallback no requiere cambios
de configuración. Los schemas de enums numéricos y las restricciones sobre enums
con mapping personalizado cambian; los enums de atoms habituales mantienen su
JSON. Regenerar schemas cacheados. Una continuación vinculada al schema anterior
debe mantener su rechazo de incompatibilidad: finalizarla con su definición
anterior o abrir una ejecución nueva tras reconciliar efectos. No modificar
aprobaciones ni relajar fingerprints para recuperar automáticamente.

**Verificación:** regresiones de arranque/conexión en dos VMs locales, owners y
snapshots independientes; historial real ReqLLM serializado y siguiente petición
HTTP/SSE, sin IO del candidato incompatible; negativos de historial incompleto,
configuración inválida y ausencia de destino compatible; schemas, constraints y
loop tool/native de enums. Las 78 focales conjuntas pasan. La integración y sus
límites se registran en el roadmap. Se corrige el lote de la revisión previa,
sin una segunda revisión independiente.

## Actualización conservadora de dependencias (2026-10-18)

El usuario exige compatibilidad con producción, incluyendo resultados, validación
y metadata, no sólo firmas. La revisión de los 45 paquetes actualiza inicialmente
el lock de JSV 0.26.0 a 0.26.1, conservando Elixir 1.18. Tras autorizar el usuario
la publicación patch 2.2.1, el manifiesto exige `~> 0.26.1`: el lock de una
biblioteca no se distribuye y por sí solo no actualiza a sus consumidores.
Sus assertions RFC 3339 más estrictas no están habilitadas por ExAgent. Una
regresión en ambos dialectos cubre strings válidos e inválidos sin casts ni cambios
del schema, manteniendo `type`/`required`. No se modifica el runtime.

Se prueba y se aplaza LLMDB 2026.10.5: elimina 17 modelos del snapshot y dos specs
existentes pierden precios/límites/capabilities tras `Model.resolve/2`. El fallback
stock no preserva esa metadata. Congelar una copia del catálogo o sintetizar esos
datos añadiría un segundo registro y riesgos contables; no se hace. Gproc 1.3
sigue bloqueado por el requisito stock de grpcbox, sólo test, sin overrides.

No hay migración de código ni cambios de API, eventos, historial, snapshots o guards;
una aplicación con JSV 0.26.0 bloqueado debe actualizar esa entrada del lock.
El lock no se distribuye a consumidores Hex: no se promete que conservar LLMDB
local impida a una aplicación resolver la release nueva con los rangos existentes.
Evidencia y límites en [dependencias](../development/dependencies.md).

## Reintentos, respaldo, caché, multimodal y cierre en `max_steps` (2026-10-12)

**Petición:** el usuario pidió comparar ExAgent con los frameworks de agentes más
usados (Pydantic AI, OpenAI Agents SDK, LangGraph, Google ADK, Mastra, Claude
Agent SDK, LangChain Elixir, Sagents, Jido, Ash AI...) y eligió cuatro features,
sin cambios incompatibles. Las evals se descartaron.

**Problemas demostrados:**
- Un 429/5xx/529 del proveedor terminaba el run; los reintentos automáticos
  estaban desactivados a propósito para que las admisiones fueran exactas.
  `Models.ReqLLM` rechaza respuestas de otro proveedor/modelo/endpoint
  (`:continuation_target_mismatch`), así que tampoco había respaldo posible.
- No había forma de pedir prompt caching. Los perfiles con tools sólo admiten
  OpenAI directo y OpenRouter y Anthropic directo rechaza historial con
  respuestas, por lo que el caso útil es OpenRouter (Anthropic/Gemini detrás).
- `run/3` estaba tipado como texto aunque `Part.User` y el adaptador ya
  admitían imágenes; no había documentos.
- Agotar `max_steps` fallaba sin respuesta aunque el modelo tuviera datos
  suficientes.

**Decisión:**
- `ExAgent.Models.Fallback` implementa `ExAgent.Model`: el bucle no cambia y
  cada petición sigue siendo una admisión. Reintenta sólo fallos sin salida
  (estados configurables; transporte/timeout opt-in porque pudieron cobrarse,
  identificados por el nuevo `RequestError.transport`). Cada intento conserva
  `settings.timeout` (timeout de recepción) y el deadline del run, expuesto en
  el nuevo `ModelRequestParameters.deadline`, acota todos los intentos. En
  streaming, sólo antes del primer evento. Perfil = intersección (calidad
  contable `:normalized` si algún modelo lo es); binding = lista de bindings;
  una reanudación vale si algún modelo acepta el historial.
- `Models.ReqLLM` gana `foreign_history: :reject | :portable`. Las comprobaciones
  de historial pasan a `foreign_reason/4`; una respuesta propia se envía igual
  que antes y, con `:portable`, lo que no puede reenviar de forma nativa (otro
  modelo, ruta o modo de reasoning) se proyecta a texto y llamadas con el
  códec `exagent.arguments/1` (sin reasoning, firmas ni metadatos).
- `Models.ReqLLM` gana `prompt_cache`: breakpoints `cache_control` en OpenRouter
  (último sistema y último mensaje) o `prompt_cache_key` en OpenAI; el resto
  rechaza antes de IO. No entra en el binding: no cambia la semántica.
- `run/3` acepta `[content_part]`, normalizada a claves string en la admisión
  (las continuaciones comparan el input con `===` tras JSON). Nueva parte
  `file` para PDF, condicionada a la modalidad `:pdf` y a un transporte que la
  envíe (OpenRouter, Anthropic, Google; OpenAI Chat de ReqLLM sólo admite
  imágenes). Partes struct o con claves no atom/string se rechazan.
- `on_max_steps: :error | :final` y `ModelRequestParameters.final_step`. En el
  último paso las tools siguen declaradas (algunos proveedores rechazan
  historial con llamadas sin `tools`) y se fuerza `tool_choice`. La instrucción
  es un mensaje de usuario sólo en la proyección de esa petición (no desplaza
  el breakpoint de caché del sistema); un reintento persistido restaura la
  proyección capturada. Una llamada a función en ese paso no se ejecuta y
  recibe un retorno `not_executed`; la guarda se deriva del paso, así que
  también vale tras recuperar una respuesta después de un crash.
- En los constructores, `max_steps` requiere un entero positivo y los dos
  presupuestos de reintentos (`output_retries` y `Tool.max_retries`) admiten
  enteros desde cero. Un límite leído como texto permitía peticiones extra
  porque la comparación entre un contador y un binario usa el orden de
  términos de Erlang. La aplicación convierte los valores del entorno antes
  de construir la definición. Un valor inválido genera `ArgumentError` con
  el nombre de la opción.

**Alternativas descartadas:** reintentar dentro del bucle (cada intento una
admisión y una intención en el journal: mucho más invasivo); reintentos en Req
(ocultos a la contabilidad y al deadline); quitar las tools en el paso final
(rompe proveedores que exigen `tools` con historial de llamadas); respaldo sólo
con el mismo modelo (no cubre caídas de proveedor).

**Impacto observable:** sólo con las opciones nuevas. Campos nuevos con valor por
defecto en `ExAgent`, `ModelRequestParameters` (`final_step`, `deadline`),
`RequestError` (`transport`) y `Models.ReqLLM`; un evento de telemetría nuevo.
Limitación: un `estimate_cost` explícito recibe el `Fallback`, no el modelo que
respondió. Los modelos de terceros pueden ignorar `final_step`: el bucle
no ejecuta llamadas en ese paso. Sin migración.

**Verificación:** tests focales nuevos (`multimodal_prompt_test`,
`on_max_steps_test`, `fallback_model_test` y casos en los tests de ReqLLM), una
revisión independiente cuyos hallazgos se corrigieron, y la suite real
`features` (casos 32–35) de `exAgentTest/chat_app`; resultados en la hoja de ruta.

## Actualización de dependencias a ReqLLM 1.28 (2026-10-12)

**Petición:** el usuario pide revisar y actualizar todas las dependencias.

**Decisión:** `req_llm ~> 1.28.0` (exige `llm_db ~> 2026.10.2`; lock en
2026.10.3) y `decimal 3.2.0` en el lock. `gproc` sigue en 1.2.0 porque `grpcbox`
(sólo test, vía `opentelemetry_exporter`) lo fija. Se mantiene la política de
requisitos limitados a parches. El resto del grafo ya estaba al día.

**Impacto:** sin cambios de API, perfiles, codecs ni snapshots. ReqLLM 1.28
endurece `billing_usage_complete` y `usage_reported` en su usage normalizado,
añade grupos de escritura de caché por TTL en streaming y precio por
`service_tier` de OpenAI, y usa `Mint.HTTP2` directamente en la sesión duplex.
`ExAgent.Message.Usage.normalized/2` sólo lee contadores públicos y los flags
`input_includes_cached`/`add_reasoning_to_cost`, así que la contabilidad no
cambia. Diferencia observable: un usage OpenAI parcial (sólo `prompt_tokens`)
conserva ahora ese contador en lugar de quedar en 0; la calidad sigue siendo
`normalized`. La caracterización stock de `qualified_accounting_test.exs` se
actualiza. Los consumidores sin lock resuelven 1.28 al actualizar.

**Verificación:** ver hoja de ruta.

## Actualización de dependencias para v2.1.0 (2026-10-08)

**Petición:** el usuario pide actualizar todas las dependencias y publicar 2.1.0.

**Decisión:** `req_llm ~> 1.27.0` (con `llm_db 2026.10.0`) y `jsv ~> 0.26.0`.
También se refresca el lock: `req 0.7.5` y `makeup 1.2.3`. `gproc` queda en 1.2.0
porque `grpcbox` lo fija. Se mantiene la política de requisitos limitados a
parches de la decisión ReqLLM 1.26.

**Impacto:** sin cambios de API, perfiles, codecs ni snapshots. ReqLLM 1.27
devuelve la espera excesiva en la cola del pool Finch como
`{:error, %ReqLLM.Error.API.Request{}}` en lugar de lanzar `RuntimeError`. La
caracterización stock se actualiza conservando el negativo de no abrir una
segunda conexión. Los consumidores sin lock resuelven 1.27 al actualizar.

**Verificación:** `bin/check` completo, 2.283 pases y 28 excluidos. E2E real por
OpenRouter sobre 1.27:

| Modelo | Smoke | Skills |
|---|---|---|
| GPT-6-Luna | 23/23 | 4/4 |
| DeepSeek V4.1 Flash | 20/23 | 3/4 |

Fallos de DeepSeek:
- Smoke 08 (`line_total` nulo en salida nativa), 09 (cabecera del ticket por
  visión) y 23 (marcador literal en Composition) fallan exactamente igual con
  1.26 en una copia temporal. Se atribuyen al modelo o a la ruta, no a la
  actualización. Los tests de loopback confirman que el `response_format`
  enviado es idéntico.
- Skills 31: el modelo responde sin cargar ninguna skill.

## Skills cargadas bajo demanda (2026-10-07; v2.1.0)

**Configuración del límite por archivo (2026-11-22).** Un límite de 64 bytes
mal escrito permitió que tanto `load_skill` como `read_skill_file` devolvieran
65 bytes de contenido. Ocurrió también al concatenar dos límites, porque
`Keyword.get/3` elige la primera coincidencia. El constructor acepta las dos
formas documentadas y señala cualquier otra antes de crear las herramientas.
Un solo patrón basta para la única opción disponible. Los hosts que compartan
configuración pueden pasar el entero explícitamente. Jido AI también configura
el tamaño máximo de recursos como parte de la política de skills del host.
[Política de recursos de Jido AI](https://jido-ai.hexdocs.pm/skills_system.html#turnkey-agent-integration)

**Índice parcial de archivos (2026-11-22).** Un archivo que se podía leer
por su ruta desaparecía del índice sin aviso al alcanzar la profundidad
máxima o al quedar entradas pendientes en el último directorio. Ahora
`load_skill` conserva la marca de truncación durante todo el recorrido,
incluso si termina sin un solo archivo visible. La marca también permite
dejar un directorio sin explorar aunque pudiera estar vacío. Comprobar su
contenido para justificar el aviso requeriría más lecturas. La restauración
tras compactar usa el resultado registrado. La distinción entre el índice y
la lectura por ruta también importa en el formato Agent Skills, que permite
referencias relativas en las instrucciones. Jido AI conserva el resultado de
la carga durante la compactación de ReAct.
[Referencias de Agent Skills](https://agentskills.io/specification#file-references)
· [Activación de skills en Jido AI](https://jido-ai.hexdocs.pm/Jido.AI.Skill.Registry.html)

**Problema demostrado:** un agente con muchos procedimientos especializados
tenía que enviarlos todos en `:instructions` en cada petición, o la aplicación
tenía que montar a mano el catálogo, el tool de carga y el filtrado de tools.
Los harnesses en los que se inspiró ExAgent (OpenCode, Pi, Claude Code, Codex)
cargan skills de forma progresiva con el formato Agent Skills (`SKILL.md`), y ese
patrón no existía en la librería. La tabla de la sección 3 tomó de Pi las capas,
eventos y sesiones, pero no su carga de recursos.

**Decisión/beneficio general:** `ExAgent.Skill`, `ExAgent.Skills` y la opción
`ExAgent.new(skills: [...])`. Se expande en los campos existentes: un tool
`load_skill` cuyo catálogo (nombre + descripción) va en su descripción,
`read_skill_file` confinado a la carpeta de cada skill (sin ocultos) y los tools
propios de cada skill. También dos capabilities:
- `ExAgent.Skills.Gate`, solo si alguna skill tiene tools, va antes de las
  capabilities del agente y oculta esos tools hasta que su skill se carga. Las
  capabilities que restringen tools después conservan la última palabra;
- `ExAgent.Skills.Restore` va al final y repone como contexto de usuario una
  skill cargada que la compactación haya quitado de `request_messages`, en la
  misma posición que el resumen de compactación (helper compartido).

Las cargas fallidas son retries para el modelo, no fallos del run, y el tamaño
de las instrucciones y ficheros está acotado.

Las skills cargadas se derivan del historial canónico, emparejando cada retorno
con la llamada de la respuesta inmediatamente anterior (hay backends que
reutilizan ids entre turnos). Así no hay estado nuevo que persistir.

**Alternativas:** catálogo en `:instructions`, que queda fijado en el historial
desde el primer turno y no se actualiza en conversaciones existentes, frente a
la definición del tool, que se reenvía y cachea con los demás tools. Un campo
nuevo en `%ExAgent{}` cambiaría la forma de las definiciones sin aportar nada a
la expansión. Añadir una dependencia YAML a todos los consumidores para leer
dos campos: se lee el subconjunto usado por metadatos de skills, sin adivinar,
y lo no soportado en campos opcionales queda como texto sin interpretar. Tools
fuera del inventario del agente: rompería la restauración de continuaciones,
que resuelve los tools seleccionados en `agent.tools`.

**Impacto/migración:** aditivo. Sin `:skills` (o con lista vacía) la definición
del agente es idéntica. Llamar a un tool oculto conserva la semántica existente
de tool no ofrecido (no se ejecuta). Cambiar el conjunto de skills cambia la
definición de `load_skill`, como cualquier cambio de tool, y una continuación
persistida con la definición anterior lo rechaza (`continuation_tools_changed`).
Los nombres siguen la regla Agent Skills; el `name` del frontmatter manda
aunque no coincida con la carpeta, porque skills publicadas para otros harnesses
no siempre lo cumplen. El contenido de las skills es del host: no concede
permisos ni ejecuta scripts.

**Verificación:** `test/exagent/skills_test.exs` (parser, validación, lectura de
directorios, carga en el loop, recarga en caliente, tools ocultos y desbloqueados
también tras turnos de Server y rehidratación desde Store, ids reutilizados,
capability restrictiva posterior, confinamiento de rutas, ocultos y symlinks de
fichero y directorio, posición de la reposición tras la `Compaction.Summary`
real). Hubo tres revisiones independientes, la segunda y la tercera a petición
expresa del usuario. Entre otros, encontraron:
- un fallo de átomos en `read_skill_file` que los tests ocultaban (corregido y
  comprobado en una VM limpia);
- la capability única que devolvía tools quitados por otras (ahora `Gate`
  primero y `Restore` al final);
- ids reutilizados entre turnos;
- cargas fallidas que terminaban el run;
- falta de cota de tamaño.

Las correcciones posteriores a la última revisión no se volvieron a revisar. Lectura de 400
`SKILL.md` reales de otros harnesses en este host: 392 aceptados, 8 rechazados
por nombres fuera de la regla (`Zotero`, `google_meet`).

## Vista previa opt-in de argumentos de tools en streaming (2026-10-04)

**Problema demostrado:** un consumidor (Dragonex) publica su prosa como argumento
de una tool de salida estructurada. Durante el stream solo llegaban deltas de
texto libre; ReqLLM decodifica fragmentos de argumentos (`tool_call_args`),
pero el puente los ignoraba y `request_stream` rechazaba cualquier otro evento
como `invalid_stream_event`, así que la interfaz no podía mostrar nada hasta
el final de la respuesta.

**Decisión/beneficio general:** `ModelRequestParameters.tool_call_deltas`
(falso por defecto) y el evento `{:tool_call_delta, %{index, name, fragment}}`.
El loop solo lo pide cuando `deps.on_tool_call_delta` es una función y entrega
cada fragmento a ese callback. Los fragmentos son vista previa: no entran en la
respuesta parcial, el historial ni la retención; las tool calls ejecutables
siguen saliendo de la respuesta terminal validada.

**Alternativas/impacto/migración:** emitir siempre el evento cambiaría lo que
reciben consumidores existentes de `request_stream`; reconstruir tool calls
desde fragmentos duplicaría la validación terminal. Aditivo y opt-in: sin
migración. Que los fragmentos lleguen troceados depende del proveedor
(medido en OpenRouter: algunos entregan los argumentos en un bloque).

**Verificación:** HTTP/SSE stock con fragmentos por codepoint, con y sin opt-in,
y callback en run; subconjunto offline de streaming/modelos/runtime en verde.

## Causa de errores Model con respuesta parcial duplicada (2026-10-04)

**Problema demostrado:** Dragonex19447/51 falla con boundary:error,6300/4096
bytes, antes de retirar un objeto entregado. Esa mesa no conserva el error
original y no prueba por sí sola que fuera truncación. La reproducción offline
sí demuestra que RequestError con una respuesta incompleta de6–8KiB, válida
dentro de P, se transforma en retention_limit_exceeded al duplicar sus bytes
en reason. Ocurre en run, stream_text, run_stream, Server y ReqLLM stock HTTP/SSE;
el caller pierde length/content_filter aunque pending_response ya contiene
la respuesta incompleta separada del historial ejecutable.

**Decisión/beneficio general:** si la copia de RequestError excede4KiB, omitir
solamente su partial_response duplicada mediante un marker:error. Conservar
finish_reason, provider/status/reason y el original acotado en RunError.partial.
pending_response. La copia omitida no conserva parts ni usage; el uso original
sigue en partial/ledger. El error proyectado vuelve a comprobar el límite4KiB;
body/reason/model arbitrarios que todavía lo excedan siguen rechazados. No
ejecutar calls parciales ni añadir un retry dentro del framework.

**Alternativas/impacto/migración:** subir el límite de error retendría datos
duplicados y no solucionaría causas arbitrariamente grandes. El caller no debe
adivinar length desde retention_limit_exceeded. Las copias pequeñas conservan
su contrato exacto. Para las grandes, consultar el texto/calls diagnósticos en
RunError.partial.pending_response; RequestError.partial_response lleva el marker
y no es historial ejecutable. Es una corrección de la candidata local, sin
cambio de codec/snapshot, SemVer publicado, version bump o publicación.

**Verificación:** rojo39/42 en dos módulos: loop, Server y stock HTTP
reproducen la pérdida de causa; el negativo de control arbitrario sigue cerrado.
Primer estímulo stock usaba un argumento inválido y no proyectaba la respuesta;
se cambia a argumento válido con texto parcial largo, sin cambiar el oráculo.
Verde inicial42; una aserción adicional de bytes del control arbitrario reproduce
26/27 y exige conservar la cifra original si la proyección tampoco cabe.
Verde ampliado102 en11,8 s incluye cinco regresiones nuevas, límites exacto4096/
+1, stream/cancelación y proyección de eventos;58 de Server/Session/persistencia/
ownership/core pasan aparte en0,6 s. Los102 incluyen diagnósticos existentes de
peer cerrado y owner death; no se atribuye limpieza de esos fixtures al delta.
Dragonex23 focales pasan en3,8 s: un corte nativo largo reintenta el mismo turno,
retira inventario una vez pese al replay y registra el cierre una vez, sin texto
privado en historia/eventos. No es cualificación live del arreglo ni una suite
completa nueva del framework. El FULL2235 anterior conserva su identidad.

## Guía del envelope de tools en el contexto backend (2026-10-04)

**Problema demostrado:** Dragonex pregunta a Ada con DeepSeek 4.1/Decart.
El flujo agota tres reintentos de invalid_tool_arguments. Dos llamadas frescas
a las APIs públicas stock de ReqLLM, buffered y stream, devuelven
record_npc_statement con speaker/statement en el nivel superior, sin el objeto
arguments exigido. No hay error semántico explícito en metadata; streaming
conserva sus diagnósticos de fragmentos. Esos argumentos no satisfacen el
envelope obligatorio, que no debe relajarse. La muestra fresca no es una
captura de las ocho respuestas fallidas de la mesa real.

**Decisión:** cuando existen definiciones cualificadas, añadir una sola guía
system al Context backend antes de normalizarlo. Explica el objeto exterior
arguments y el caso sin parámetros. Sin tools no se añade. Es responsabilidad
del perfil de transporte, aplicable a cualquier consumidor; no contiene reglas
Dragonex ni cambia mensajes del caller/historial canónico. No añade reparaciones,
unwrapping, defaults ejecutables o capacidades ficticias. Envelope1/validación
lógica, continuation/routing/none y guards previos conservan sus contratos.

**Alternativas/impacto:** el schema solo no bastó para este modelo; repetir la
guía en cada descripción consume más contexto. Añadir instrucciones a cada app
expone un detalle del adaptador a todos los consumidores. La guía soft mejora
la codificación, sin prometer obediencia o aceptación universal; añade un pequeño
prefijo al request efectivo. No requiere migración de snapshot/codec ni cambia
la API lógica. No version bump/publicación.

**Evidencia:** nuevo test de entrega, ausencia sin tools, caller intacto y guía
única; rojo 14/15. Primer verde 14/15 descubre un índice absoluto antiguo en el
fixture de history: se localiza el único assistant por rol y se mantiene la
assertion de envelope único. 131 tests req_llm offline pasan en 14,5 s. No se repite
FULL 2235 ni otras fronteras sin delta. El primer comando tomó tooling 1.20.0
incompatible con Hex; seleccionar explícitamente 1.20.3/OTP 29.0.5 permite probar
sin reparar configuración global. Diagnósticos previos con historial ajeno y
adapter inyectado en stream rechazan antes de IO por sus guards, que siguen
intactos. En Dragonex, 21→28 en 11,564 s da habla literal humana, respuesta PNJ y un
testimonio atribuido, sin retries de argumentos; solo cambia facts y conserva
reloj/recursos/otras mesas. Historial/proveedor estocásticos impiden concluir un
SLA o una mejora semántica general. No se cambió stock ReqLLM.

## Operación prolongada de observabilidad (2026-10-03)

**Problema demostrado:** owner death puede dejar tracking ReqLLM hasta prune;
timeouts del exporter recrean workers y perfiles HTTP que upstream no libera.
La limpieza manual es fácil de omitir en una app, y la cola finita no acota el
número de reinicializaciones del exporter durante la vida de un processor.

**Decisión/beneficio:** Maintenance es un child opt-in supervisado que llama al
prune público sólo para el bridge integrado, con TTL/cadencia explícitos y stats
sin datos de peticiones. BoundedProcessor añade `max_exporter_restarts` y contadores:
al agotar el presupuesto deja de admitir, descarta pendientes y permanece
unavailable. Un callback de error que termina no consume ese presupuesto.

**Alternativas/impacto/migración:** un scheduler propio sigue siendo válido;
no instalar mantenimiento oculto ni inferir que una petición antigua está muerta.
La aplicación debe fijar TTL mayor que todas sus peticiones, incluyendo standalone
y retries. No se inspeccionan perfiles privados, se parchea ReqLLM/exporter ni se
cierra inets compartido. El default de reinicios sigue infinity; usar un entero
para acotar recreaciones por instancia, sabiendo que un restart SDK/VM lo resetea.
No se añaden transporte, cambios de snapshots o semántica de efectos. Los nuevos
campos de stats/telemetry del processor son numéricos y aditivos.

**Verificación:** lifecycle/scope del child,32 owner deaths HTTP/SSE y4 requests
activos; presupuestos0/1 y muerte idle; control OTLP real con un perfil y socket
superviviente explícito. Observabilidad94casos pasa en1.18/28 y1.20/29.
La incompatibilidad de métricas ReqLLM/experimental0.6 y la limpieza HTTP upstream
siguen separadas. Ver [límites conocidos](../development/known-limits.md).

## Contrato de extracción nativa del consumidor (2026-10-03)

**Problema demostrado:** el caso08 DeepSeek devolvía comercio/moneda null, válidos
para el changeset parcial de la demo pero incorrectos para su oráculo E2E.
El control con ambos campos requeridos pasa; volver al contrato nullable reproduce
el fallo. La declaración del consumidor no expresaba la exigencia del escenario.

**Decisión/beneficio:** usar un changeset de extracción nativa con ambos campos
obligatorios en la fixture del consumidor. ExAgent ya refleja required/no-null
y valida localmente; no se introduce un contrato de biblioteca nuevo. La demo
parcial mantiene su caso de uso. El oráculo independiente sigue comprobando valores.

**Alternativas/impacto/migración:** rellenar datos, relajar el oráculo o cambiar
todos los campos opcionales de ExAgent a required ocultaría el problema o rompería
extracciones parciales legítimas. Cambiar sólo el prompt no declararía la exigencia
local. Sólo cambia el tipo/schema del escenario08; no hay migración de snapshots,
guards, accounting o adapters, ni cambios de runtime/lock. Cada app declara sus
requisitos reales en su changeset, no mediante reglas de dominio en ExAgent.

**Verificación:** tres regresiones offline y caso08 real por modelo sobre la
fixture final; cinco controles en total conservan reversal rojo, fuente y ledger.
Ver [límites conocidos](../development/known-limits.md). Una salida requerida
todavía necesita validación semántica; no se demuestra determinismo universal.

## Actualización stock ReqLLM 1.26 (2026-10-02)

**Problema y autorización:** el usuario solicita adoptar ReqLLM 1.26.0 y validar
la integración antes de publicar v2. La frontera inicial se aceptó con 1.24.0;
su requisito limitado a parches excluía las nuevas versiones. 1.26 requiere
llm_db 2026.9.8.

**Decisión y beneficio:** usar versiones Hex oficiales `req_llm ~> 1.26.0` y su
catálogo requerido. En el lock raíz sólo cambian esos dos paquetes; se conservan
Req, Finch, Mint y las demás entradas compatibles. Los consumidores sin lock
resuelven sus propias versiones y requieren aceptación independiente. Se reciben
correcciones upstream de uso/caché, esquemas y transporte sin fork ni parser wire.

**Alternativas:** conservar 1.24 mantiene una base anterior a esos cambios;
permitir todos los minors sin comprobarlos no acepta sus contratos. Se mantiene
una base actualizada, limitada a parches, con pruebas públicas sobre la versión elegida.

**Impacto y migración:** no se habilitan perfiles adicionales ni cambian codecs,
snapshots, autoridad o límites. El accounting permanece normalized/estimated;
nuevos campos upstream no convierten por sí solos números en observados. 1.26
conserva bloques Anthropic `redacted_thinking` como `provider_block`: el guard de
thinking sigue rechazando antes de IO y un bloque recibido sin esa opción
rechaza explícitamente, en vez de desaparecer de la continuación canónica.
El requisito de dependencia cambia dentro de la candidata v2 aún sin publicar;
no hay bump/tag ni publicación del nominal 1.3.0.

**Verificación:** la caracterización anterior detecta el cambio de Anthropic;
su reemplazo comprueba el bloque público exacto, cero IO con thinking y rechazo
del bloque devuelto. Una nueva regresión comprueba cache read/write por separado,
input inclusivo y reasoning sin doble suma. Suite, runtimes, artefacto, consumidores
y perfil real se registran por fuente en el recibo de la actualización; las
aceptaciones históricas 1.24 no se renombran como ejecuciones 1.26.

## Coste de normalización JSON y canonicalización (2026-10-02; CI030)

**Problema demostrado:** el CI completo descubre vencimientos durante pruebas
de continuación. En una reproducción acotada de Frame10, 81 ACK implican unas
385 mil canonicalizaciones y 15 millones de construcciones de JSON Pointer.
La normalización construía rutas escapadas para cada valor válido; canonical
volvía a codificar y decodificar el árbol ya normalizado antes de ordenarlo y
codificarlo otra vez. El coste afecta cualquier consumidor de estas primitivas.

**Decisión/beneficio:** la normalización conserva segmentos de ruta y construye
el mismo Pointer sólo al informar un error. Canonical normaliza, ordena las
claves y usa el encoder estricto de Jason una vez. El árbol normalizado contiene
sólo escalares JSON, listas propias y mapas con claves UTF-8 únicas: ordenar sus
pares no introduce duplicados. Se conservan rechazo de colisiones, structs,
términos opacos y UTF-8 inválido; el validador de objetos ordenados externos
`JSON.encoded_result` permanece intacto, incluido el gate de argumentos ReqLLM.

**Alternativas/impacto/migración:** subir leases o serializar pruebas ocultaría
el coste; una caché introduciría identidad e invalidación innecesarias. Esta
optimización conserva bytes canónicos v1, distinción 1/1.0, orden de arrays,
errores/Pointers, digests y formatos persistidos. No cambia límites, reservas,
timeouts, autoridad ni codecs; los registros existentes no necesitan migración.

**Verificación:** comparación diferencial de 1.015 entradas contra la fuente
anterior, con casos inválidos, Unicode, escapes y números extremos; regresiones
de codec y argumentos. El mismo escenario perfilado de 81 ACK baja de 27,205 a
18,968 segundos en la copia privada con dos schedulers y tracing. Esa medición
no garantiza una latencia de producción ni sustituye la suite remota integrada.
El estado de CI y sus límites quedan en la hoja de ruta y verificación.

## Slot portable de tools Frame10 (2026-10-01; implementación)

**Problema demostrado:** los defaults ordinarios asignaban un slot de1MiB a cada
tool. Frame10 reserva cuatro proyecciones JSON con escape máximo6×:24MiB por call,
antes de ejecutar una sola tool, frente al registro máximo8MiB. Las regresiones
SequenceRun de tools, accounting y C7 fallaban `record_limit` antes del callable.

**Decisión/beneficio:** Frame10 intersecta el slot determinista de payload/historia
con un techo portable64KiB por tool. Conserva las cuatro reservas independientes,
metadata, cleanup, admisión exacta y registro8MiB.24×64KiB=1.5MiB por call; cinco
calls vivos necesitan7.5MiB más metadata. El techo **no garantiza admitir cualquier
batch/profundidad**: el historial y otras reservas pueden impedir su admisión.
Runtime y transición CAS derivan la misma cota, persistida en `tool_return_bytes`;
restore conserva esa cota y las intersecciones de autoridad sin ampliarla.

**Alternativas/impacto:** reducir el default público a64KiB limitaría también texto
ordinario; aumentar el registro rompería el bound; repartir el saldo por orden de
terminación daría cotas distintas según scheduling. El nuevo techo sólo afecta
Frame10 experimental. `ExAgent.run` ordinario y lifetimes7/8/9 conservan sus slots,
y `max_payload_bytes:1MiB` sigue aplicando a las otras fronteras. Una tool durable
que excede el slot produce marker/error fatal, sin truncación ni callback replay.
Se comprueban tanto el término retenido como sus bytes canónicos `Outcome` sin
usage: el envoltorio portable también debe caber. Exactamente65536 bytes se retienen;
65537 producen marker con bytes/límite y bloquean el wrapper. El uso observado se
mantiene aparte y nunca se cobra dos veces por el raw, wrapper o delegado.
Consumidores que necesitan retornos grandes deben guardar el recurso externamente
y devolver una referencia portable acotada. No hay migración automática de datos.

**Omisión tipada:** un paso de secuencia puede confirmar el output omitido y cerrar
el cursor, igual que9, pero la API devuelve error de checkpoint y no ejecuta el
sucesor. Un delegado omitido no puede completar como raw válido del padre; ese guard
permanece. Verificación/red-green y límites se registran en R6 al cerrar la vertical.

## Delegación ejecutable y cierre causal Frame10 (2026-10-01; integración)

**Problema/beneficio:** los validadores CAS10 anteriores no ejecutaban la composición
desde callbacks reales. El productor y restore comparten ahora el árbol, autoridad,
admisión y journal originales: una secuencia puede delegar, drenar trabajo admitido,
pausar con varias aprobaciones y continuar desde bytes en una VM nueva. El catálogo
explícito enlaza definition/policy/model_ref antes del loader. Finales históricos no
cargan ni repiten el Model ni los efectos ya confirmados.

**Quiescencia/ACK:** el Writer registra sus workers y espera DOWN antes de emitir
pause o failed desde el owner. Un ACK perdido conserva el token exacto y bloquea IO;
`retry_checkpoint` sólo confirma el mismo comando, nunca ejecuta callbacks. Recover
es explícito y fenced. Un raw delegado confirmado antes de admitir su wrapper puede
continuar; un wrapper admitido cuyo control falta conserva incertidumbre. Dos
reanudadores compiten por una sola claim CAS, no por callbacks duplicados.

**Cierre de errores:** los controles fatales confirmados de tool, retención,
accounting rechazado o preparación host seleccionan el frontier por orden estructural.
Los efectos ya admitidos drenan antes del cierre; conservan fuente, raw, observación,
subtotal y contadores exactos. El host previo al efecto nunca inventa una tool intent.
El accounting rechazado conserva su marker y disponibilidad parcial sin sumar uso
inválido. No se admite failed por un string de error, un Model sin confirmar o un
efecto incierto; esos guards, la recuperación explícita y su falta de refund siguen.

**Resultado delegado grande:** node_complete comprueba la proyección raw contra el
slot persistido del padre. Si no cabe, confirma failed con un error y marker derivados
de la respuesta Model y la historia text/typed exactas, no de un resultado omitido o
preimagen ausente. Mantiene esa historia y el uso confirmado; el padre recibe un raw
fatal canónico y no ejecuta su wrapper. La evidencia comprueba hash, estado Model,
posición, attestation typed y límite. No permite fallos NODE/root genéricos.

Si el resultado cabía en el slot persistido pero el host reduce su cota al restaurar,
la prevalidación del raw precede al callback wrapper. Se asienta un final omitido y
control fatal usando las fases CAS ya existentes, conservando raw, efecto, child
completed y ledger históricos. No cambia el slot persistido ni permite replay.
La admisión durable del wrapper y el check de deadline siguen siendo previos; si
se pierde su ACK, los guards de incertidumbre siguen activos. Tampoco un mensaje
de error ordinario cambia retry=true: sólo accounting rechazado fuerza retry=false.

**Alternativas/impacto/migración:** cerrar ante cualquier excepción fabricaría
certeza; reejecutar automáticamente callbacks podría duplicar efectos. Se conserva
la diferencia entre fallo confirmado e IO incierta. Los permisos actuales intersectan
la autoridad original; una denegación de una call ask aprobada se registra como
no-efecto con su binding exacto. Frame10 es el nuevo productor de composición para v2;
restore7/8/9 mantiene sus certificados sin migración, nuevos modos o ampliación de
límites. Cualificación externa, router/fan-out/fan-in y otros cierres Model/root
quedan separados. Evidencia acumulada y límites en R6; ninguna publicación.

## Reserva composicional exhaustion10 (2026-09-29; aceptación interna recibida2026-10-01)

La review demostró que `max(success, failed + exhaustion)` no cubre copias
terminales junto a reservas success de siblings todavía pendientes. La candidata
Record calcula para cada alternativa A `A + sum(max(E_i - a_i, 0))`: E_i son las
copias terminales completas de un nodo pendiente; a_i es exclusivamente su slot
retirado en esa alternativa. Es el máximo sobre todos los subconjuntos de nodos
que pueden agotarse, no préstamo entre siblings. Raw/outcome se cuentan completos
sin descontar además los créditos de resultados; frontier/control/recibos conservan
su contabilidad independiente. No sumamos todas las reservas sin crédito propio:
esa alternativa conservadora rechazó un escenario existente de8MiB.

Impacto: admisión más temprana de record_limit donde antes se confirmaba una
respuesta imposible de terminar. Mismo esquema/Retry terminal, sin migración,
límites mayores ni truncamiento. Fuente±1 del probe ahora rechaza antes en−1 y
cierra en exact/+1. El original histórico sigue rojo porque su control
«roomy» usa el coste posterior del sink como presupuesto de una fuente nueva,
menor que la reserva corregida. Padre autorizó sólo una copia nueva con límite roomy
Record.max_bytes() y etiqueta correspondiente: fuente/sink y assertions±1/refund
intactos. Copia2/2 verde; no aumenta límites de producción ni modifica el original.

Matriz permanente10 casos: ocho variantes source±1 con descriptores pequeños/65536,
preimagen ausente/histórica exacta,0/1/3 retries,0/1/3/6 siblings,1/2/3 agotamientos,
éxito previo plain/typed y settled, Unicode/control/nested escaping, IDs/recibos512,
límites tool256/4096/65536 y ambos órdenes de agotamiento. Coste bytes+reserva no
crece por atestación terminal/finish ni consumo success ya atestado; otros nodos/
calls permanecen intactos salvo outcome parental propio. Dos negativos mantienen
rechazos de corrupción y raw que excede su bound (incluso con checkpoint roomy).
Fuente/sink original868234/866148; mixed1243401 y step230768. Gates10 nuevos,
69 existentes seleccionados y10 oracle/legacy; compile118WA/formato/diff0.
Es evidencia CAS sintética, no aceptación independiente/productor10/VM/R6.

## Output exhaustion CAS10 (2026-09-29; aceptación interna recibida2026-10-01)

El runtime ordinario añade el último Retry diagnóstico al agotar output_retries sin
incrementar used; el certificado anterior contaba todos los Retry como permisos de
continuación. Se conserva OutputResolution1 (`decision=retry`, mismas claves): sólo
en contexto real10, la atestación de la respuesta Model actual confirmada, descriptor/
fingerprint exactos, N permisos históricos consumidos y used=limit=N puede terminar
el nodo. La misma CAS añade sus partes una vez, conserva respuesta/contadores/uso,
marca failed con error portable canónico y selecciona fatal NODE; si es delegado,
materializa además raw parental canónico sin ejecutar/inventar wrapper. El último
Retry certificado es evidencia de validación fallida, **no permiso de otra IO**.
Sólo esa entrada terminal queda fuera del contador, nunca un offset global.

Selección CALL/NODE por ruta estructural confirmada; nodo antes de sus propias calls,
sin llegada/IDs aleatorios. Fatal cierra nuevas admisiones; outcomes/wrappers previamente
admitidos y agotamiento de una respuesta ya confirmada pueden drenar. Preparing,
wrapping y efectos running/unknown impiden finish; un failed genérico no obtiene
certificado. Finish existente conserva raw, hijos completed, parciales, cualificación
de uso y Scope2; aplica refund del claim vigente una vez, sin nueva aritmética.

La reserva antes de validar una respuesta agotada cubre atestación e historia:
descriptor máximo existente65536 (o preimagen histórica del mismo fingerprint),
diagnóstico acotado por reason4096 considerando su codificación previa y escapes,
sibling stubs de identidades ya conocidas, raw/control delegado y recibo propio.
Estas copias pertenecen a la alternativa failed, no al resultado exitoso simultáneo.
Un child agotado ya no puede iniciar wrapper/consumo parental: se retiran sólo sus
slots futuros, conservando bytes materializados. Frontier y control final siguen
independientes; nodo terminal gasta un recibo propio. No límites mayores ni garantía
para payload arbitrario que exceda las cotas/admisión CAS.

Alternativas rechazadas: enum exhaust/version nuevos, request sucesora ficticia,
incrementar used al fallar, inferir agotamiento del texto/status, borrar evidencia o
ejecutar validadores al decode. Beneficio: cierre failed verificable sin habilitar
retry/IO ni perder el diagnóstico original. Legacy7/8/9, productores y restore siguen
intactos; sin migración, publicación o nueva API. Pruebas real-CAS sintéticas en R6
implementation; no callbacks/VM/quiescencia viva ni aceptación producto10/R6.

## Crédito de control final/recibos CAS10 (2026-09-29, revisión pendiente)

Problema reproducido: con recibos escapados máximos, call_wrap admitido en el máximo
de prefijos reales1378383 no podía guardar un fatal legal de4096 bytes JSON; exigía
1382090, sin IO/contribuciones intermedias. El allowance fijo16384 seguía cobrado
además del control materializado. No demuestra un defecto de max(success,cancel).

Record separa4116 bytes de ese allowance por call: crecimiento máximo de
`{"retry":false,"error":<4096 bytes>}` desde null. Se reserva fuera de las alternativas
terminales, y sólo su crecimiento JSON materializado recibe crédito. No se acredita
raw/control, frontier, resultados, siblings ni historia futura por esos mismos bytes.
El allowance restante12268 y los cuatro slots de resultados conservan su función;
un control nil gasta0, retry true es un byte menor. No límites mayores ni truncamiento.

La variante child demostró además un recibo sin consumir: a diferencia de effect,
child/host no tienen raw_or_future que libere el recibo de finalización. Al settled
se gasta uno de sus ocho recibos propios, sin crédito adicional para effect. La
resolución confirmada gasta uno de los dos recibos del batch; consumo libera el pool
restante, no resta esos créditos otra vez. La rama exitosa conserva capacidad para
settlement/resolution/consumption con returns4096 y recibos máximos.

Beneficio: el wrapper admitido puede persistir su final legal sin volver a pagar
evidencia ya guardada. Alternativas rechazadas: aumentar límites, reducir returns,
omitir evidencia, relajar guards o elegir el threshold después del sink. Mismo
Record2/Frame10 experimental, legacy7/8/9 intacto y sin migración/API nueva. Pruebas
CAS/roundtrip y fuente±1 en R6 implementation; no callbacks/VM/productor10 ni cierre
R6. Otros orígenes fatal/recovery permanecen cerrados; revisión independiente pendiente.

## Cierre failed de call-fatal confirmado CAS10 (2026-09-29, revisión pendiente)

Problema demostrado: el fatal final ya confirmado cerraba nuevas admisiones pero
carecía de consumidor terminal. `finish` interno10 ahora cierra esa frontera con
owner/fence/epoch vigentes: exige todos los efectos confirmados/no unknown y ningún
call preparing/wrapping. Los efectos/Model y wrappers previamente admitidos drenan
por sus operaciones existentes; no se autoriza otro Model/batch/dispatch/wrapper.
Es certificado de fases persistidas con entradas trusted sintéticas, **no prueba
de inventario de PIDs, worker drain vivo ni promesa de preempción atómica**.

En la misma CAS, calls no settled pasan a blocked conservando binding/source/raw,
observaciones y outcomes; settled/final/control e hijos completed no se reescriben.
Sólo nodos no terminales elegibles pasan a cancelled, conservando frame/snapshot y
el error portable seleccionado por orden estructural confirmado. Un hijo cancelled
no fabrica ToolReturn ni outcome externo not_executed. Un completed requiere su raw
parental atómico, incluso blocked. Preparing/wrapping/efecto running o unknown
impiden cierre/refund; el registro previo sigue inspeccionable. Orígenes failed-child
todavía no admitidos permanecen cerrados, nunca se convierten en cancelled.

Raíz cursor/state failed + frontier quiescent conserva el error exacto y todos los
resultados parciales confirmados en los nodos completed. No consume un batch/Model
ficticio, no proyecta raw como éxito final ni avanza el prefijo. Reutiliza únicamente
Budget.refund/confirm_refund del claim vigente y libera ownership una vez; no cambia
aritmética, Scope2, costes, cobertura nil ni contribuciones históricas. Get devuelve
status failed y el record data-only; delete terminal respeta cutoff y retención;
reset_snapshot sigue rechazado para snapshot estructural, no crea historia agente.
Composition.resume10 continúa cerrado, incluso terminal; no RunError público10 aún.

Capacidad antes de admisión: se reserva el máximo entre copias de cierre exitoso
tool/output y copias de cancelación (error JSON≤4096 por nodo y crecimiento de estados),
dos destinos mutuamente excluyentes. Recibos y frontier se reservan separadamente,
sin doble crédito de resultados ya materializados. Failed no puede consumir después
historia/output, por lo que libera slots futuros, sin borrar evidencia real. No
garantía universal de capacidad para toda contribución/callback posterior admitida.

Alternativas rechazadas: borrar incertidumbre, fabricar returns/consumo, relajar
guards globales, reembolsar delegados o habilitar restore10 parcial. Mismos formatos
experimentales, sin migración7/8/9 ni nuevo motor/ledger/API de reconciliación. Fatal
raw/host/root/node, exhaustion/output_failed/retention-fatal, recovery/uncertain,
cancel/expire generales y productor10/VM/R6 siguen pendientes y cerrados. Evidencia
real Store CAS/roundtrip y límites en R6 implementation; requiere review acumulada.

## Fatal de control final CAS10: incremento parcial (2026-09-29, anterior al cierre)

Problema: el guard global impedía confirmar el error definitivo de un wrapper ya
admitido. `call_settle` ahora persiste resultado/control/fuente y cierre de frontier
en la misma CAS; el certificado selecciona sólo controles finales confirmados,
ordenados por step/delegate-call path, request step y posición original del call.
No deduce errores desde status/texto ni usa llegada, IDs aleatorios o orden de mapa.
La selección puede cambiar al confirmar otro wrapper previamente admitido; el cierre
no se reabre. Approval-drain cede ante fatal sin publicar approvals ni refund.

Tras cierre sólo se admiten `outcome` de intents existentes y `call_settle` de
wrapping existente, con owner/fence/epoch vigentes. No nuevos Model, batch, dispatch,
before/after hooks, pausa ni éxito. Raw, observaciones, accounting y child completed
se conservan; final wrapper puede diferir de raw. Una callback ambigua sigue marcada,
sin replay/reconcile implícito. Esto no demuestra preempción ni worker drain vivo.

Se reserva una proyección adicional de frontier antes del batch: error JSON≤4096,
tres IDs≤512 bytes con escape máximo y metadata/epoch. Al materializarla se acredita
sólo su tamaño, sin crédito doble contra slots tool/output. Puede rechazar admisiones
antes que el subset anterior; no cambia límites ni borra evidencia. No garantiza toda
secuencia de callbacks/contribuciones en el límite mínimo del batch.

Alternativas descartadas: aceptar errores sin cierre atómico, cerrar sólo después
de consumir batch, fabricar ToolReturns o habilitar failed sin certificado. Mismo
esquema experimental10, sin migración7/8/9 ni productor10. **Pendiente** fatal raw/host,
orígenes root/node, output_failed/exhaustion, resolución fatal consumible, blocked y
cancelación estructural, failed terminal/refund/fachada y capacidad de esos cierres.
No es cierre de fatal10/R6. Tests CAS trusted sintéticos y límites en R6 implementation;
revisión independiente pendiente.

## Cierre exitoso estructural CAS10 (2026-09-29, revisión independiente pendiente)

`step_output`10 consume la respuesta final del step activo y conserva su snapshot,
historia, input/link y resultado portable, avanzando a between_steps o completando
raíz atómicamente. Texto se deriva de la respuesta Model confirmada; output tipado
consume la atestación success existente. No se acepta resultado libre en el comando.
El último step libera ownership y aplica Budget.refund/confirm_refund existentes
una sola vez al saldo del claim actual; no cierra Scope con aritmética nueva ni
reembolsa cada delegado. Scope2/authority/usage y recibos históricos se conservan.

El certificado global revisa todos los nodos, no sólo la hoja seleccionada: terminal
exige descendientes completed y batches consumidos/resueltos, sin raw/wrapping,
approval activa ni efectos inciertos. Cursor completed y estado completed coinciden.
El input raíz y prefijo confirmado no se reescriben. El siguiente input identity
se vincula al output previo; un mapping host conserva su input atestado y versión
del binding sin ejecutar su función en decode. Esto es trusted-producer attestation,
no prueba criptográfica de snapshots arbitrarios ni prueba semántica del callback.

Problema/beneficio: el subset CAS anterior cerraba delegados pero no podía avanzar
steps ni representar el éxito raíz. Se reutilizan Frame10/Record2/OutputResolution1,
sin nuevo esquema, modo o ledger. Se descartan insertar journals finales, simular
versiones/contextos, reejecutar mappings y activar un restore10 parcial. Reservas
typed previas se conservan; respuesta plain reserva copia result y recibo antes de
su ACK, incluyendo delegado raw residual sin doble crédito. No garantiza capacidad
para IO posterior, nuevas contribuciones o wrappers arbitrarios.

`Continuation.get` inspecciona el terminal data-only. **Composition.resume10 sigue
cerrado por CompositionRestore**, incluso completed: la fachada con binding de
definición y proyección pública es un consumer seam pendiente, no una autorización
para activar runtime10. No catálogo/deadline/claim/callback en lectura Record/get;
la futura fachada debe conservar definition binding requerido. Legacy7/8/9 intactos,
sin migración automática, bump o publicación. Fatal/exhaustion/outputfailed,
cancel/expire/uncertain/recovery10 siguen rechazados. Pruebas CAS no son VM/hooks
reales/quiescencia viva/SQL/R6; gates y limitaciones en R6 implementation.

## Reserva de consumo output10 (2026-09-29, corrección pendiente de revisión)

La review reprodujo dos ACK de atestación acotada que después no podían consumir
history/result bajo el mismo checkpoint_limit, sin IO intermedio. Record reserva
ahora sólo los slots pendientes del output actual en cursor response: tamaño JSON
del string parts para su copia en history, crecimiento result sobre null y crecimiento
canónico raw/outcomes/observación para un delegado succeeded. Estos últimos descuentan
exactamente los mismos dos créditos que libera la reserva tool al materializarse;
no se prestan esos bytes a history/result. Los mapas singleton acotan puntuación y
claves escapadas. El resto de slots tool futuros y su holgura permanecen intactos.

Cada output pendiente añade un recibo al horizonte existente (IDs escapados máximos,
contadores y timestamp acotados). Al consumir desaparecen ese recibo y las copias
pendientes, que pasan a bytes reales; entries históricas no vuelven a cobrarse. El
horizonte no aumenta por consumir: revision+steps conserva su cota y el incremento
unitario del contador/cursor cabe en la holgura existente. Ninguna evidencia se borra.

Beneficio: rechazar output_resolution antes de ACK si no cabe su consumo obligatorio,
no bloquear después. Se descartan reducir arbitrariamente el payload, subir el límite,
truncar evidencia o rechazar todo output. Corrección del subset10 no publicado, sin
migración7/8/9 ni cambios de productores/accounting; no promete capacidad universal
para nuevas contribuciones, IO o transformaciones wrapper arbitrarias. Oráculos reales
CAS verifican límites derivados±1, escapes JSON, recibos máximos, siblings/replay,
consumo y wrapper admitidos; no aceptan producto10/VM/R6. Gates en R6 implementation.

## Output tipado/retry CAS10 interno (2026-09-29, pendiente de revisión)

El guard global rechazaba todas las output resolutions aunque sus helpers ya
describían response suspendida y retry consumido. Se integra ese contrato en las
operaciones reales: `output_resolution` atesta el resultado trusted del productor;
`output_consume` añade exactamente sus parts e incrementa output_retries_used sin
crear request; `node_complete` de delegado consume success y confirma child+raw
canónico en una CAS. La siguiente request sólo se admite con frontier abierto.
No se ejecutan validadores/hooks durante transición/decode, ni se reconstruye su
semántica desde args originales. La atestación no autentica snapshots arbitrarios.

El certificado global correlaciona cada entrada con Model confirmado, descriptor/
fingerprint, identidad, hash, posición e historia completos, límite y contador de
retries; rechaza orphans, consumo duplicado y mezcla con batch de la misma request.
Contribuciones Model/tool permanecen en Scope2, sin repricing ni contribución nueva
por retry-consume, terminalchild, raw, wrapper o settle. Success tipado conserva el
resultado validado por el productor, que puede diferir de los argumentos Model.

Alternativas descartadas: convertir status para reutilizar legacy, request sucesora
ficticia, ejecutar callbacks al decode o validar sólo helpers sin consumidor CAS.
Beneficio: detener admisiones durante approval-drain sin perder retry confirmado,
decidir/reclaim y continuar una sola vez con evidencia persistida. Mismos formatos
OutputResolution1/RequestData2/Frame10, nueva operación interna de consumo; no modo
público, auto-upgrade7/8/9 ni bump. Productor9 y motores legacy intactos. Exhaustion/
fatal sin certificado global, rootterminal, recovery/uncertain/cancel/expire y output
omitted continúan rechazados: no se inventa pausa/éxito ni se borra progreso.

Verificación con entradas trusted sintéticas y Store ETS/CAS+roundtrip cada ACK;
no acredita hooks reales, inventario de workers, VM10/SQL ni producto R6. Resultados
y delta exacto en R6 implementation; requiere revisión independiente.

## Accounting CAS10 interno (2026-09-29, pendiente de revisión)

El guard global de usage no nulo impedía conservar contribuciones Model/tool aun
con fuente y operación correlacionadas. Las operaciones CAS10 ahora escriben juntas
respuesta/Outcome, observación tool y operación Scope2, y proyectan la suma ancestral
en snapshots. Model conserva usage de su respuesta; ToolReturn omite usage por su
contrato de historia, por lo que `outcome` tool acepta un input trusted opcional
`usage` y lo conserva en la observación y ledger existentes. No se cambia el codec
Outcome/Message ni los formatos Usage/Scope2. Wrapper, consumo, recibos y retorno de
delegado no contribuyen otra vez. No se ejecutan estimadores históricos: costes y
calificación se propagan tal como los aporta la contribución, sin repricing ancestral.

La completitud10 usa disponibilidad, no la presencia de subtotales enteros. Los
certificados legacy conservan su regla anterior. El seam autorizado de ScopeLedger
decodifica nil con su decoder existente antes de Usage.sum: ausencia produce cobertura
unavailable/partial, no cero. Las proyecciones vacías/enteramente ausentes de snapshot
conservan su representación previa; al haber uso observado manda la suma del ledger.

Requests/batches se admiten una sola vez; token/coste se comprueban retrospectivamente
con UsageLimits y límites efectivos persistidos en cada ancestro. Un resultado ya
admitido puede superar el umbral, pero no autoriza otro efecto. Accounting inválido,
retenido o que no cabe rechaza la CAS sin mutar la fila; no fabrica éxito/fatal ni
borra progreso previo. Capacidad JSON incluye los créditos de cierre y recibos previos:
no se promete que toda contribución válida en su límite individual quepa en toda fila.

Se descartan ignorar usage, nil→zero, reejecutar callbacks y un ledger alternativo.
Beneficio: conservación verificable de disponibilidad/calidad/procedencia/coste y
contadores host separados. Extensión interna10 no publicada; sin migración7/8/9 ni
version bump. Evidencia:26 casos nuevos realETS/CAS con inputs sintéticos, no productor/
VM10. Tras autorización puntual se actualizó sólo el antiguo rechazo Model no nulo:
commit con operación/counters exactos y cero observado distinto de nil; el rechazo
wrapper permanece intacto. Regresión235 y2 probes separados pasan; compile112WA,
formato/diff verdes. Históricos rojos preservados; detalle en R6 implementation.
Output resolutions/retry, rootterminal, uncertain/fatal/cancel/expire siguen cerrados.

## Correcciones causales CAS10 (2026-09-29, pendientes de revisión independiente)

La revisión bloqueante reprodujo cuatro defectos dentro del subset: nuevo Model
sobre historial omitted, final child unknown tratado como resuelto, reserva raw
cobrada otra vez al materializarse y rechazo host post-hook contrastado con args
originales. Se corrigen sin abrir productor10 ni recovery: admisión y certificado
global exigen contexto realmente ejecutable; final unknown rechaza conservando
wrapping/raw/child, sin final/refund inventado. El fallo malformed/schema observado
lo atesta la transición fenced desde preparing: descriptor existente, identidad/hash
original y status/retry/control canónicos; no recalcula args anteriores al hook ni
inventa binding efectivo. Hash/coherencia no prueban autenticidad de un host arbitrario.

La reserva conserva cuatro slots de6×tool_return_bytes más16384 por call y cleanup/
receipts aparte. Descuenta sólo materialización JSON demostrable de raw.result,
call.result y leaf.outcomes: tamaño JSON de cada string menos4 (null), limitado
individualmente a6×limit. El slot futuro de history y toda holgura fija permanecen;
no se descuenta crecimiento ajeno ni se reduce coeficiente/aumenta checkpoint_limit.
Cuando consume, la historia ya está dentro del tamaño real de la fila. Alternativas
descartadas: borrar evidencia para continuar, recovery implícito, rebajar reservas
sin prueba o deducir el motivo post-hook desde args originales.

Beneficio: fail-closed para contextos/incertidumbre fuera del subset, y capacidad
ya admitida utilizable para cierre acotado. Formato interno10 no publicado, sin API,
auto-upgrade ni cambio de contratos7/8/9; filas10 antes toleradas con nueva request
inexecutable o final unknown ahora rechazan. No migración reparadora de evidencia.
Oráculos realETS/CAS y roundtrip, límites JSON/retorno±1 y controles de identidad en
los tests frame10_causal_controls/frame10_closure_control; resultados y límites en
R6 implementation. Revisión independiente requerida, no aceptación del producto.

## Checkpoint interno Frame10: operaciones CAS (2026-09-29, pendiente de review)

El nuevo consumidor es **Store.transition**, no Writer ni Composition: construye
Record2/Frame10 desde create, con owner/attempt/fence/epoch y operaciones estrechas.
Admite B→D, sibling settled y dos asks, suspensión/pausa, decisiones públicas
parciales y reclaim/frontier_open. Cada ACK del test pasa encode/decode. La evidencia
de entrada es trusted/sintética; no prueba inventario de workers, quiescencia BEAM,
resolver host, SQL ni productor/VM10. Los productores y restore7/8/9 siguen intactos.

Problema demostrado: RequestData1 guarda sólo el hash del descriptor y no permite
seleccionar exactamente inputD desde args con prompt_arg no-default. RequestData2,
seleccionado sólo con contexto estructural10 interno, añade tool_descriptors con
la preimagen exacta del fingerprint existente. Mismas claves tools/descriptors,
digest verificado; delegation sólo presente cuando existe, nunca null añadido.
Descriptor1 conserva refs/prompt_arg portable. No se resuelven módulos/callbacks al
decode y el hash no concede permiso de ejecución. Se descartan inferir args.prompt,
usar child.link.input inexistente y consultar catálogos vivos desde Record.decode.
Legacy RequestData1 conserva bytes/contrato; migración direccional experimental,
sin auto-upgrade, modo público nuevo, bump ni publicación.

Raw/effect/observación y final/outcomes se confirman juntos. Child completed→raw
es una CAS; call_wrap debe confirmarse antes de call_settle, que puede atestar Y
aunque raw/child.result sea X, sin reejecutar hooks. Source/binding/raw/terminalchild
no se mutan. Recibos idempotentes nunca habilitan otra fase. Host unknown/decode/
schema usa binding null y nombre/hash originales; permission_denied preparado
conserva su proyección. Reasons se reciben en la operación de fallo, no se deducen
del error portable colapsado. Capacidad o CAS fallida conserva el baseline, no
fabrica settled/not_executed. Reservas conservadoras de cierre incluyen preimagen,
receipts y expansión de retornos; 8MiB/checkpoint_limit son techos, no capacidad
prometida. Budget mantiene su aritmética y refund sólo al confirmar pause.

**Subset, no cierre completo del mandato:** uso externo no nulo, output resolutions
(incluido retry), terminal raíz, recovery de callbacks y fatal/output_failed siguen
rechazados globalmente. Contadores host sí son exactos; ausencia de uso no equivale
a coste cero. Hooks/retention con control fatal rechazan sin falsa pausa/refund.
Los certificados de output/source anteriores siguen disponibles, no se relabelan
como operaciones aceptadas. Integrar estos pendientes y quiescencia real es requisito
antes de productor10 completo. Verificación:113 focales (14 nuevos),207 regresiones
legacy; detalle y errores históricos en R6 implementation y REPORT externo.

## Incremento interno Frame10: fuente de delegado (2026-09-29, anterior al checkpoint CAS)

El probe del journal demostró dos razones originales distintas con el mismo error
portable y distintos ToolReturn legacy. Frame10 elige explícitamente una proyección
**lossy**: hijo failed con error válido no nil produce identidad exacta del call
padre, status failed, content=error.message, usage=nil, sin payload_omitted nuevo;
control conserva retry=false y el error completo (code/details/omitted). El helper
`ToolEvidence.child_raw10/2` usa el encoder actual. El futuro productor10 y restore
deberán compartirlo, nunca combinar reason_msg(original) con message persistido.
No recupera información descartada ni ejecuta callbacks/Retention.reason.

Beneficio: bytes deterministas desde una sola fuente portable. Alternativas
descartadas: fingir reconstrucción inyectiva o introducir una segunda autoridad raw.
Success conserva output exacto; omitted success y cancelled no fabrican retornos.
El certificado SOURCE no afirma que output hijo sea el resultado final del padre:
schema/afterhooks y atestación final pertenecen a fases posteriores.

Es preparación interna para el formato10 no publicado, sin migración automática
7/8/9 ni cambios a error/1/delegación ordinaria. Su futura admisión requiere gates
de producto separados; no hay bump/publicación. Tests sintéticos verifican conversión,
links, bytes/control y ausencia de efectos/accounting ficticios, no productor/VM/CAS.
Host sólo admite aquí la variante permission_denied observada en
execute_effective_call: denied, mensaje exacto, retry=false/error=nil, pre_dispatch.
No prueba autoridad actual ni permite deducir otros errores desde su status.
Los demás caminos predispatch y los certificados de wrapper/fatal siguen pendientes.

## 1. Visión

ExAgent aspira a ser una biblioteca/framework de agentes de propósito general
para Elixir: conectar la mayoría de proveedores relevantes, crear agentes con
poca configuración, invocar tools y componer flujos desde una llamada sencilla
hasta sistemas con estado, streaming y coordinación multi-agente.

El objetivo es una base de alta calidad que pueda mantenerse y ampliarse durante
años sin rediseñar continuamente sus contratos. Ser completo no significa
incluir todas las funciones en el núcleo ni prometer que todos los proveedores
ofrecen las mismas capacidades. La complejidad adicional debe ser opt-in.

Debe ser a la vez:

- **Ergonómico como pydanticAI** — tools con schema derivado del tipo, output
  estructurado con changesets, dependencias tipadas, capabilities/hooks.
- **Robusto al operar** — supervisión, telemetría, límites de uso y ownership
  explícito de tareas y conversaciones.
- **Idiomático del BEAM** — aislamiento y coordinación mediante procesos OTP
  cuando el caso lo requiere, manteniendo la definición de agente separada de
  una ejecución o proceso concreto. Delegar como tool también es composición
  válida; la recuperación de efectos necesita contratos adicionales a OTP.

ExAgent es **agnóstico**: no asume ningún dominio. El caso motor (una partida
de D&D en Phoenix con DM + bots + humanos en tiempo real) es el banco de
pruebas, pero el diseño sirve para soporte multi-agente, pipelines de
investigación, editores colaborativos, etc.

Las aplicaciones del autor, incluida WhoamAI, son bancos de pruebas, no la
especificación de la librería. Una solución específica se queda en la aplicación
salvo que revele una necesidad general y encaje en las capas de ExAgent.

## 2. Principios

1. **Core y runtime por capas** (inspirado en Pi). `ExAgent.run/3` es one-shot
   y no exige un Server conversacional; puede utilizar tareas para tools y
   ownership. Sobre él, capas opcionales: Server → Session → Store, usando
   sólo las que el consumidor necesita.
2. **Definición distinta de proceso.** Un agente es configuración reutilizable.
   Runs, conversaciones y coordinadores pueden tener owners supervisados con
   responsabilidades distintas. Reiniciar uno no revierte ni deduplica efectos
   externos; delegación como tool y mensajería OTP son técnicas complementarias.
3. **Ergonomía pydanticAI**. Deps (DI) tipadas vía `RunContext`, `deftool` que
   deriva JSON Schema de anotaciones `::`, output estructurado vía Ecto con
   retry, capabilities como middleware, `UsageLimits`.
4. **Agnóstico y componible**. Session = "interacción con estado coordinada
   entre participantes", no "partida". Model/Store/Compaction/PubSub y policies
   tienen contratos intercambiables; Tool agrupa schema y callable.
5. **Event-driven para tiempo real**. Cada capa emite eventos tipados (text
   deltas, tool calls, run steps, lifecycle) por PubSub. Cualquier UI
   (LiveView, CLI, channel) se suscribe. Convergencia de Pi + opencode + alloy.
6. **Sin dependencias forzadas**. DB-free por defecto (como hoy). Phoenix,
   Oban, Postgres, Redis son adaptadores opt-in, nunca requeridos.

### 2.1. Política de evolución y compatibilidad

**Dirección acordada con el autor el 2026-09-05:** construir ahora una base muy
sólida para poder ser más consistente después. La compatibilidad es una
preferencia de diseño importante, no una prohibición absoluta de mejorar un
contrato defectuoso.

Las aplicaciones conocidas del autor todavía no están en producción, lo que
permite afrontar ahora correcciones estructurales con menor coste de migración.
Eso no permite asumir que ningún consumidor externo de Hex dependa del contrato
publicado. Las versiones 1.x ya publicadas siguen sujetas a SemVer.

- **Preservar por defecto.** Preferir cambios internos o aditivos que resuelvan
  bien el problema sin alterar contratos válidos. No renombrar firmas, opciones
  o resultados por gusto, ni reorganizar capas sin un beneficio concreto.
- **Corregir la base cuando compense.** Aceptar cambios incompatibles si eliminan
  inconsistencias, problemas de seguridad, costes operativos o limitaciones
  generales que una solución compatible mantendría o agravaría. Una arquitectura
  más simple y coherente puede justificar una migración puntual.
- **No añadir deuda de compatibilidad sin necesidad.** Un alias, adaptador o modo
  anterior puede facilitar una migración real; debe tener alcance y criterio de
  retirada. No duplicar permanentemente dos semánticas solo por evitar reconocer
  una ruptura, ni eliminar compatibilidad barata y útil por principio.
- **Diseñar para extensiones previsibles, no hipotéticas.** Nuevos proveedores,
  tools o stores deben encajar mediante contratos pequeños y explícitos.
  No convertir cada diferencia de proveedor en una condición del loop central
  ni introducir un framework dentro del framework para usos sin evidencia.
- **Reconocer todos los contratos observables.** Compatibilidad incluye firmas,
  defaults, resultados y errores, esquemas JSON, eventos y su orden, historial,
  snapshots y semántica de cancelación, reintentos y uso. Mantener la aridad no
  basta para considerar un cambio compatible.
- **Comunicar y versionar.** Documentar impacto y migración antes de publicar;
  usar deprecación gradual cuando sea práctica y una major cuando cambie un
  contrato estable de forma incompatible. No publicar cambios estructurales
  silenciosamente como patch ni usar la fase temprana como excepción a SemVer.

### 2.2. Qué justifica un cambio de contrato

Antes de implementar una ruptura, dejar una decisión breve en este documento
con estos puntos; trasladar la migración y el impacto publicado al changelog:

1. **Problema demostrado:** caso reproducible, inconsistencia o limitación
   concreta. Separar lo observado de una hipótesis sobre rendimiento o uso.
2. **Beneficio general:** qué mejora para ExAgent y sus consumidores, no solo
   para la aplicación que motivó el cambio.
3. **Alternativas:** por qué una corrección interna, extensión compatible o
   adaptador no resuelve suficientemente el problema; coste de mantenerlo.
4. **Impacto y migración:** qué contratos cambian, qué consumidores conocidos
   los usan y qué deben hacer. Considerar datos persistidos y efectos externos.
5. **Evidencia:** regresión del problema, tests de contrato y escenarios de
   integración. Si cambia un adaptador, comprobar su backend real cuando sea
   necesario y registrar lo que no se haya podido verificar.
6. **Salida estable:** versión prevista, documentación y criterio para considerar
   cerrado el cambio. Evitar encadenar rupturas pequeñas del mismo concepto
   por no haber revisado antes sus relaciones con las demás capas.

No hace falta una propuesta extensa para cada bugfix. La profundidad de la
justificación y la verificación debe ser proporcional al impacto del cambio.

`ExAgent.new/1` acepta claves de definición únicas y las valida antes de
expandir skills o resolver el modelo. Pasar `:permissions` al constructor
ignoraba la restricción. Una errata o un `:max_steps` duplicado podía permitir
una herramienta en el paso final. Avisar habría permitido el mismo efecto.
El error muestra solo los nombres de claves inválidas. Las opciones de turno
van en `run/3` o en la petición al Server y `Keyword.merge/2` resuelve la
precedencia al combinar defaults. La sonda comprobó las dos rutas corregidas
con cero callbacks y los ejemplos siguen usando las claves del constructor.

`run/3`, las variantes de streaming y reanudación, y las peticiones de Server
validan claves únicas en su frontera. Una errata de `:permissions` o dos
políticas en una lista podían dejar pasar una herramienta. El Server valida
en el llamante para que un rechazo conserve la cola y el estado durable.
El registro previo y el suelo de permisos se obtienen al restaurar la
continuación. Ignorar un valor seguiría dejando ambiguo qué política se aplicó.
El host puede combinar defaults con `Keyword.merge/2`. La regresión comprueba
ausencia de IO, registro aprobado idéntico y espacio de cola intacto.

Una política de ejecución debe ser `nil` o `ExAgent.Permissions`. Antes,
`false` actuaba como una política ausente en el run ordinario y delegado, y
la misma opción fallaba al representar el frame durable. El ámbito valida
la política y las restricciones heredadas al admitir cada nodo. Denegar
la herramienta al despacharla aún consumiría una petición de modelo con
una configuración inválida. El host puede omitir la política o pasar `nil`
cuando no quiere añadir una restricción, y usar `Permissions.new!/1` para
denegar. Las pruebas comprueban el rechazo sin peticiones del agente afectado,
sin efectos y con el registro estructural listo para reanudar.

Composition y Flow comprueban los valores de ámbito de cada entrada de
`:step_options` antes de abrir o reclamar el registro. Una política inválida
reservaba tiempo y dejaba obsoleta la referencia aprobada. Un límite de
concurrencia de tipo incorrecto podía desaparecer al combinarlo con el
límite guardado, permitiendo ejecutar el paso. La comprobación reutiliza las
reglas de admisión de la hoja, incluido el estimador de aridad uno. Esperar
al paso seleccionado permitiría escrituras con opciones inválidas en un run
nuevo. El host corrige la lista, incluidas las entradas de pasos ya cerrados
o sin seleccionar, y puede repetir con la misma referencia vigente.

Server y Session comprueban claves de arranque conocidas y únicas antes de
crear el proceso. Una errata o un `:store` duplicado permitían confirmar una
mutación en memoria que desaparecía al reiniciar con el backend correcto.
Documentar la precedencia dejaría abierta esa pérdida de persistencia.
El error de argumento indica qué claves revisar sin incluir los valores.
El host puede corregir la clave o resolver overrides con `Keyword.merge/2`.
La prueba confirma ausencia de registro de proceso y de IO del Store.

Una Session que agota su política publica `:session_done` con la revisión y
el resultado del checkpoint de esa transición. Un suscriptor antes podía
esperar indefinidamente después de que `end_turn/2` devolviera `:done`.
Consultar el estado periódicamente duplicaría el mecanismo de eventos.
El consumidor puede refrescar la vista al recibir el evento o ignorarlo.
El proceso sigue vivo y la restauración lee el estado guardado sin emitir
otra transición. Una política finita y una restauración con ETS cubren ambos
desenlaces.

Las mutaciones administrativas de Continuation exigen claves conocidas y
únicas antes de consultar el registro o llamar al autorizador. Concatenar un
callback permisivo y otro restrictivo podía guardar la aprobación con el
primero. Documentar la precedencia seguiría permitiendo el mismo fallo. Usar
`Keyword.merge/2` deja explícita la elección del host. Las listas compartidas
de reintento pueden incluir el ID y la revisión del registro. El binding de
reintento sigue determinando ambos valores. Las pruebas comparan los registros
completos y comprueban que las opciones ambiguas tampoco llaman al autorizador.

La admisión de `Jobs.start/4` usa el mismo camino que las herramientas en
segundo plano. Al expirar la espera, la llamada directa propagaba el mensaje
de OTP con el nombre y las funciones del trabajo, aunque este pudiera
ejecutarse después. Sanear el exit con un átomo dejaría al host sin ID para
consultarlo. El resultado `{:error, {:delivery_unconfirmed, job_id}}`
conserva la correlación. El host sustituye el manejo del exit por un match
y consulta el trabajo o el recibo de negocio antes de reenviarlo.

`Job.error` llega a las herramientas de consulta y a las notificaciones.
Formatear interrupciones o errores ricos podía copiar argumentos del host a
esas superficies. Un límite de bytes seguía dejando visibles los valores
que aparecían al principio o al final del error. Las interrupciones muestran
la categoría y un aviso para verificar efectos. Jobs proyecta los errores
de ejecución y proveedor con el mismo diagnóstico que OTel. Un checkpoint
incierto se describe sin inspeccionar su resultado. El callback puede devolver
`{:error, texto}` para ofrecer un diagnóstico deliberado al lector.

### 2.3. Base sólida antes de estabilizar

La fase actual prioriza consolidar lo existente antes de multiplicar funciones.
Estos son criterios de cierre, no garantías que ya se hayan demostrado:

- **Contratos coherentes entre capas:** mensajes, outputs, llamadas y resultados
  de tools, errores, uso, eventos e historial tienen significado explícito y
  no cambian accidentalmente al pasar del core al Server o a una Session.
- **Integración de proveedores extensible y honesta:** contrato común pequeño,
  capacidades y restricciones documentadas por backend. Distinguir soporte de
  texto, tools, streaming y salida estructurada; rechazar o explicar una
  capacidad no soportada, nunca degradarla en silencio. Compartir adaptadores
  compatibles donde tenga sentido sin ocultar particularidades necesarias.
- **Tools fiables:** argumentos y resultados validados, identidad de llamadas
  coherente, errores y permisos explícitos, cancelación y reintentos definidos.
  Un fallo no debe repetir silenciosamente un efecto externo; la app sigue
  siendo responsable de la idempotencia y seguridad de sus propias tools.
- **Operación acotada:** propiedad de tareas, cleanup, backpressure, límites de
  contexto/uso y observabilidad comprobados. Medir memoria, concurrencia y
  latencia en escenarios representativos antes de prometer eficiencia.
- **Ergonomía validada:** ejemplos mínimos ejecutables para crear un agente,
  cambiar de proveedor y llamar tools, además de escenarios con estado. Probar
  consumidores de distintos dominios para no diseñar únicamente para un juego.
- **Evolución verificable:** matriz de pruebas offline y de proveedores reales,
  migración de aplicaciones conocidas revisada, cambios de snapshots/eventos
  versionados cuando corresponda, documentación que distingue soporte probado,
  limitaciones y objetivos futuros.

Al cerrar esta consolidación, los contratos públicos revisados pasan a ser una
base estable. Las mejoras posteriores deben preferir extensiones y adaptadores,
con deprecaciones planificadas cuando hagan falta. Estabilizar no significa
congelar el producto ni prometer que nunca habrá otra major: significa reducir
las rupturas estructurales a decisiones excepcionales y bien justificadas.

### 2.4. Investigación de consolidación (2026-09-08)

La revisión de implementación, frameworks/harnesses y observabilidad está en
[la investigación archivada](https://github.com/akorda-software/exagent/blob/main/docs/archive/2026-09-consolidation/research.md).
Distingue evidencia local, fuentes externas,
limitaciones y propuestas pendientes de decisión con el autor; no introduce
contratos nuevos ni autoriza una reescritura o migración de consumidores.

Puntos a resolver antes de estabilizar: paridad del loop entre sync/stream,
validación y autoridad de tools, uso y efectos parciales, alcance de presupuestos
y permisos en delegación, recuperación y observabilidad desacoplada. La
instrumentación neutral OpenTelemetry se implementó y verificó posteriormente
en C6 (8.6–8.7). Langfuse/Opik como destinos de referencia todavía requieren
aceptación práctica; no hay una plataforma elegida.

Las afirmaciones históricas de este documento sobre proceso por agente,
superioridad frente a Python/TS y equivalencia entre snapshots y durabilidad no
deben interpretarse como garantías verificadas. La investigación propone separar
definición, ejecución, conversación y coordinación, y distinguir recuperación de
estado de reanudación segura de efectos externos. El mapa usa históricamente
`Provider`, pero el behaviour publicado actual se llama `ExAgent.Model`.

El autor ha pedido concretar el plan antes de implementar. El orden operativo,
dependencias y criterios de cierre están en
[el plan histórico de consolidación](https://github.com/akorda-software/exagent/blob/main/docs/archive/2026-09-consolidation/action-plan.md)
(2026-09-09). Preparar este plan no fija
nuevas firmas, el destino de observabilidad ni el alcance final de reanudación;
esas decisiones se resuelven en las unidades indicadas.

Preferencia del autor aclarada el 2026-09-09: priorizar funciones sin licencia
comercial a calidad comparable; aceptar funciones avanzadas comerciales si una
mejora relevante de observabilidad lo justifica. La selección final exige la
prueba de C6; esta preferencia no autoriza compras ni fija un backend obligatorio.

## 3. De qué nos inspiramos (comparativa)

| Fuente | Qué tomamos de ella |
|---|---|
| **pydanticAI** | Estructura del `Agent` (instructions/tools/output/deps/model/settings/capabilities), `RunContext[deps]`, `UsageLimits`, delegación con usage compartido, taxonomía de los 5 niveles de complejidad, `agent.iter()` (iterar el grafo nodo a nodo). |
| **alloy** | Agente como GenServer supervisado, async dispatch vía PubSub, **context compaction** summary-based, **cost guard** (`max_budget_cents`), **prompt caching**, memory primitive como behaviour, telemetría por capa, `until_tool` para output estructurado. |
| **normandy** | Coordinación multi-agente reactiva (`race`/`all`/`some`), **sesiones distribuidas en tiers**, guardrails (admission control), MCP/A2A, circuit breakers, batch. |
| **Pi Agent** | **Separación de capas** (ai / agent-core / AgentSession / SessionManager / Runtime), `AgentState` explícito, **eventos** (`subscribe`), **árbol de sesiones** con branching/fork/clone, steer/followUp mid-stream, ResourceLoader. |
| **opencode** | **Primary vs subagents**, **permissions** `allow`/`ask`/`deny` con globs (human-in-the-loop), config de agente (mode/steps/task-permissions), **sesiones como árbol** (revert/unrevert), patrón server+SDK+SSE, compaction como agente oculto del sistema. |
| **Anthropic SDK / tool-use** | Loop canónico (tool_use → ejecutas → tool_result → repite; `stop_reason`), `strict:true`, distinción client/server tools. Tu `run/3` ya lo implementa. |

## 4. Mapa de módulos

```
ExAgent (lib)
│
├── Núcleo funcional — EXISTE
│   ├── ExAgent.run/3 · run!/2 · run_stream/3        one-shot: model ⇄ tools
│   ├── ExAgent.RunContext[deps]                     DI + usage + messages + tool info
│   ├── ExAgent.Tool · ExAgent.Tools (deftool)       JSON schema derivado del tipo ::
│   ├── ExAgent.Schema · OutputSchema                Ecto → JSON schema + validate + retry
│   ├── ExAgent.Message · Part                       request/response/usage, serializable
│   ├── ExAgent.ModelSettings · UsageLimits          temperature; límites tokens/requests/tool_calls
│   └── ExAgent.Capability · Capabilities            middleware componible (hooks before/after)
│
├── Layer 1 — Agente con estado — NUEVO
│   └── ExAgent.Server          GenServer supervisado
│         · chat/3 · stream/3 · send_message/3 (async → evento)
│         · AgentState: agent + history + usage + model + status + pending
│         · emite eventos (text_delta · tool_call_finished · run_finished)
│         · steer/2 · abort/1   (cancelar o encolar follow-up)
│
├── Layer 2 — Sesión / Coordinación — NUEVO (agnóstico)
│   ├── ExAgent.Session         GenServer
│   │     · lifecycle: new/join/leave/start/turn/pause/resume/close
│   │     · participantes: humanos + pids de ExAgent.Server (vía Registry)
│   │     · turn policy (behaviour): round_robin · initiative · supervisor · custom
│   │     · shared_state: struct app-defined (Ecto) — "el mundo"; tools acceden vía deps
│   │     · broadcasts SessionEvents por PubSub
│   └── ExAgent.Coordination
│         · delegation_tool  (pydanticAI: agent-as-tool, usage compartido)
│         · handoff          (trivial: mensaje entre procesos)
│         · (futuro) race/all/some
│
└── Cross-cutting — behaviours / adaptadores
    ├── ExAgent.Store           behaviour  ·  snapshots · ETS (dev) → Postgres (prod)
    ├── ExAgent.Model           behaviour  ·  ReqLLM stock | Test | custom
    ├── ExAgent.PubSub          behaviour  ·  None | Local Registry | Phoenix.PubSub | custom
    ├── ExAgent.Compaction      behaviour  ·  summary-based; se engancha como capability
    ├── ExAgent.Permissions     (futuro)   ·  allow/ask/deny + approval human-in-the-loop
    └── ExAgent.Telemetry       EXISTE     ·  eventos en todas las capas
```

## 5. Los 5 niveles de complejidad (pydanticAI) y cómo los cubre ExAgent

ExAgent debe servir para cada nivel sin que el superior contamine al inferior:

| Nivel | pydanticAI | ExAgent |
|---|---|---|
| 1. Agente único | `Agent.run()` | `ExAgent.run/3` (one-shot, sin procesos) |
| 2. Delegación (agent-as-tool) | tool que llama a otro agent, `usage` compartido | `ExAgent.Coordination.delegation_tool/2` |
| 3. Hand-off programático | código de app encadena agents | app code entre `ExAgent.Server` (procesos) |
| 4. Graph / FSM de control | `pydantic-graph` (lib aparte) | `ExAgent.Session` + `TurnPolicy` (FSM sobre participantes) |
| 5. Deep agents | planning + files + delegation + sandbox + durable | Session + compaction + delegation + approval + Store durable |

Estos niveles no fuerzan una forma de ejecución. La mensajería y supervisión OTP
facilitan ownership e aislamiento en Elixir; otros lenguajes también ofrecen
procesos y runtimes durables. Session/Store no sustituyen un motor de replay de
efectos, y agent-as-tool puede usar tareas supervisadas perfectamente válidas.

## 6. Modelo de eventos (convergencia Pi + opencode + alloy)

Regla central: **eventos y telemetry no son lo mismo**.

- `ExAgent.Event` es el contrato de UI/runtime. Lo consumen LiveView, CLI,
  Channels, logs de producto, tests de flujos y cualquier proceso interesado.
- `:telemetry` sigue siendo observabilidad técnica. Lo consumen métricas, OTel,
  dashboards y alertas. Puede emitirse en paralelo, pero no sustituye al evento.

Un evento es un envelope versionado y serializable:

```elixir
%ExAgent.Event{
  version: 1,
  id: "evt_...",
  seq: 12,
  type: :tool_call_finished,
  source: :run,
  occurred_at: ~U[...],
  run_id: "run_...",
  request_id: "req_...",
  agent_id: "agent_...",
  session_id: nil,
  participant_id: nil,
  payload: %{tool_name: "save", tool_call_id: "call_1", status: :unknown, success: false,
             step: 1, duration_ms: 200, duration_measured: false},
  metadata: %{}
}
```

Terminología fija:

- **run**: una invocación completa del loop (`ExAgent.run/3`) para un prompt,
  incluyendo retries y tool calls hasta producir output final o error.
- **run step**: una request al modelo + su response + el batch de tools que esa
  response dispare.
- **session turn**: turno de un participante dentro de `ExAgent.Session`. No se
  usa `turn` para pasos internos del loop, para no mezclarlo con D&D/soporte.

Eventos previstos en el diseño inicial. El catálogo vigente, agrupado por
emisor, está en la documentación del módulo `ExAgent.Event`.

```
:run_started · :run_finished · :run_failed
:run_step_started · :run_step_finished
:message_created
:text_delta · :thinking_delta
:tool_call_started · :tool_call_finished
:usage_updated
:server_request_queued · :server_request_cancelled
:approval_requested
:compaction_started · :compaction_finished
:session_started · :participant_joined · :participant_left
:session_turn_changed · :shared_state_updated · :session_closed
```

`Server` emite `:server_request_queued` al insertar una petición en la cola
volátil. El suscriptor puede enlazar la espera y la ejecución por `request_id`.
En ese momento `run_id` es `nil` y el payload contiene sólo la posición de
inserción (`:front` o `:back`). Una consulta a `health/1` da el número de
peticiones pendientes, pero ese total por sí solo no identifica la petición.

La admisión exige el mismo `request_id` textual de 1 a 512 bytes UTF-8 que
acepta el registro de continuación. Aplicar esa regla también en memoria
permite serializar el ID de los eventos y conservarlo al activar la persistencia.
La ausencia del ID, `nil` y `false` solicitan uno generado por el Server.

Una salida de `GenServer.call` durante la admisión asíncrona podía llevar el
prompt y las opciones al informe de caída del llamante. En la prueba con el
Server suspendido, el turno se ejecutó después de vencer la espera. La API
devuelve `{:error, :delivery_unconfirmed}` al perder la respuesta y conserva
los rechazos de admisión explícitos. Aumentar el tiempo de espera seguiría
exponiendo el mensaje si cae el proceso. El host migra el manejo de la salida a
una rama sobre la tupla y puede suministrar un `request_id` para correlacionar
antes de decidir si vuelve a enviar.

En `Server.chat/3` y `resume/2`, la llamada espera el resultado del turno.
La salida de OTP exponía el prompt o las dependencias incluso después de que
una herramienta hubiera ejecutado su efecto. Estas APIs devuelven
`{:error, :result_unconfirmed}` al perder la respuesta. Un exit saneado todavía
terminaría al llamante y un error de admisión daría una señal incorrecta si el
turno ya terminó. El host migra el manejo a la tupla y consulta eventos o
historia para chat y el registro para resume. La sonda con ETS conservó el
resultado confirmado de una herramienta tras la caída del Server durante resume.

`Server.decide/3` usa el mismo resultado sin confirmar. El exit de OTP podía
incluir el actor y la función de autorización aunque la decisión ya tuviera
recibo en el Store. Documentar el exit habría dejado esos datos en el llamante.
La API usa una tupla y conserva el replay del comando original. Tras matar el
Server antes del acuse, repetir la decisión devolvió el mismo registro y la
herramienta se ejecutó solo en la reanudación explícita.

Los controles de cancelación, cambio de modelo, reset y checkpoint de Server
devuelven la misma tupla. El exit de `set_model/2` incluía el modelo enviado y
el reset podía haber guardado la nueva revisión antes de perder la respuesta.
Conservar la salida de OTP habría dejado esa configuración en el diagnóstico
del llamante. El host pasa a manejar la tupla y verifica el resultado por
la vía de cada operación. Repetir un reset puede borrar turnos posteriores.
Reinstalar un modelo con estado puede reiniciar su progreso tras otro turno.
Una cancelación dirigida conserva la identidad del run. Jido Await distingue
la señal de cancelación de la finalización. Temporal permite dirigir la
cancelación a un run concreto. Las sondas de ETS y de la cola verificaron un
reset guardado y la finalización del turno siguiente tras el timeout del control.
[Cancelación en Jido](https://jido.hexdocs.pm/await.html#cancellation) ·
[Cancelación en Temporal](https://docs.temporal.io/develop/go/workflows/cancellation#request-cancellation)

Para cancelar desde una interfaz, `Server.abort_run/2` compara el `run_id` del
evento `:run_started` con el de la ejecución activa y cancela en el mismo
callback de GenServer. Comprobar el estado y llamar después a `abort/1` deja
tiempo para que empiece otro turno. Dos turnos pueden compartir un
`request_id` elegido por el host. Una continuación reanudada conserva su
`run_id`; mientras está pausada, la llamada devuelve `{:error, :run_not_active}`.

Transporte: `ExAgent.PubSub` es un behaviour pequeño, no una dependencia.

- `:none` / `ExAgent.PubSub.None`: default sin side-effects.
- `ExAgent.PubSub.Local`: PubSub local con `Registry` de claves duplicadas.
- `ExAgent.PubSub.Phoenix`: adaptador opcional que llama a `Phoenix.PubSub`
  dinámicamente si la app lo tiene instalado.
- `custom`: cualquier módulo que implemente `broadcast/3` y, si aplica,
  `subscribe/2`.

Los mensajes publicados usan la forma `{:exagent_event, %ExAgent.Event{}}`.
La difusión es de mejor esfuerzo. `PubSub.broadcast/3` conserva los rechazos
explícitos del adaptador y convierte un fallo del callback en un error que
Server y Session ya saben registrar. Antes, una excepción durante el aviso
podía interrumpir la transición incluso después de un efecto. Phoenix
propaga también el resultado de la suscripción para que el host decida
cómo recuperarla. Tras la reconexión, el suscriptor relee el estado.
Las operaciones de suscripción distinguen un rechazo explícito del backend
de una llamada sin confirmación. La sonda con Registry creó la suscripción
antes de un exit y la eliminó antes de devolver una respuesta inválida.
Repetir el alta automáticamente podría duplicar cada entrega. El host
recibe la operación y el módulo para recuperar el estado de su suscripción.
Jido Signal Bus identifica sus suscripciones por ID. En Local y Phoenix,
el propio proceso suscriptor puede retirar todos sus registros del tema y
volver a suscribirse una vez.
[Phoenix.PubSub](https://hexdocs.pm/phoenix_pubsub/Phoenix.PubSub.html#subscribe/3)
· [Jido.Signal.Bus](https://jido-signal.hexdocs.pm/Jido.Signal.Bus.html)

Al cambiar de conversación en el mismo proceso, `PubSub.unsubscribe/2`
permite retirar sus altas del topic anterior. Antes había que conocer el
registro interno de Local o usar directamente el backend de Phoenix. La baja
es opcional para adaptadores existentes y conserva los mensajes ya encolados.
Topics recomendados: `"exagent:agent:<agent_id>"` y
`"exagent:session:<session_id>"`.

## 7. Cómo encajan dominios concretos (demuestra agnosticidad)

- **D&D (caso motor).** DM = `ExAgent.Server` con tools de DM; bots = `Server`
  con tools de jugador; la partida = `Session` (initiative order = TurnPolicy,
  mundo = `shared_state` Ecto). La `Session` es el único writer del mundo; los
  tools reciben en `deps` un servicio/ref de sesión y piden cambios mediante la
  API de la Session. Humanos = LiveView publicando acciones a la Session; tiempo
  real vía PubSub.
- **Soporte multi-agente.** Supervisor = `Session` con TurnPolicy
  supervisor-driven; especialistas = `Server`; handoff = delegación; guardrails
  = capabilities.
- **Pipeline de investigación.** `Session` lineal/ramificada; cada paso un
  `Server`; compaction entre pasos; resultado estructurado (Ecto).
- **Chat asistido simple.** Solo nivel 1: `ExAgent.run/3` + tu propio store.
  No pagas la complejidad de Session.

## 8. Decisiones de diseño clave (con rationale)

### Corrección G3 de ACK de borrado Postgres — 2026-09-27

El probe real G3 sobre la fuente3108b3b demostró `transition(delete)` exitoso con
`record: nil` aunque RLS conservaba la fila; el control independiente con trigger
`BEFORE DELETE RETURN NULL` observa la misma frontera. El adapter ignoraba el
resultado efectivo de DELETE. Para confirmar la eliminación exige ahora
`DELETE ... RETURNING key` con exactamente la clave física esperada, siguiendo el
patrón de UPDATE existente. Cero filas devuelve `{:error, :conflict}` y provoca
rollback; los errores SQL originales se conservan. No se identifica la causa como
RLS porque cero filas también puede proceder de un trigger.

El beneficio general es que un ACK no afirma una eliminación inexistente.
Alternativas descartadas: aceptar cualquier respuesta SQL exitosa mantiene el
defecto; releer o modificar políticas añade IO o altera autoridad sin necesidad.
No cambia Store, schema, codecs ni política de retención. El consumidor debe tratar
conflict como fallo de persistencia y resolver su configuración/estado, sin asumir
borrado ni reintentar efectos. Ausencia previa sigue `:not_found`; replay válido de
receipt sigue sin escribir. No se inventa idempotencia después de borrar evidencia.

Regresión pública Repo scripted: rojo10/12 (falso ACK y SQL sin RETURNING), después
41/41 en SQL/Store/cleanup/retention, seed37556. Recepción coordinada posterior
`msg_8249d33f7914`: worker G3 importó únicamente Postgres4b89 y revalidó los probes
EXACTOS RLS456aff0b y trigger/controls ef48bbd9, rojo exit2→verde exit0; la fila
bloqueada permanece con error y el control positivo borra. Primitivos8 y C7runtime3
también verdes según ese reporte. Informe G3 completo y review independiente del
delta/C7 siguen pendientes; esta recepción limitada no declara G3 total aceptado.
Recepción final posterior `msg_12a78ba009d5`: G3 acepta el fix y el perfil real
PostgreSQL17.11 READ COMMITTED; informe identificado y cleanup en
`../archive/2026-09-27-external-gates-receipt.md`. No es aceptación C7 independiente
ni de todo despliegue SQL. Corrección del contrato experimental de la futura major,
sin bump/publicación aquí.

- **Alloy/Normandy son referencias, no dependencias runtime por defecto.** Se
  toman sus técnicas (event envelopes, backpressure, compaction, stores por
  tiers, circuit breakers), pero ExAgent no debe wrappear otro framework salvo
  que un adaptador opt-in lo justifique.
- **DB-free, behaviours everywhere.** El framework no posee DB ni cola. Store,
  PubSub, Compaction son behaviours. Evita acoplar a Postgres/Oban/Phoenix
  (lección de alloy y del README actual).
- **Server = conversación con estado; Session = coordinación.** `ExAgent.Server`
  conserva history/usage/model y ejecuta runs. No decide turnos entre
  participantes ni conoce `shared_state`. Eso pertenece a `ExAgent.Session`.
- **Session = FSM sobre participantes.** No es "una partida"; es una máquina de
  estados genérica coordinando N participantes con una política de turnos. Un
  `TurnPolicy` behaviour permite round-robin, initiative, supervisor, o custom.
- **Session es single-writer del `shared_state`.** Los tools nunca mutan el
  mundo directamente. Reciben deps de dominio que llaman a la Session, que
  serializa la actualización, emite `:shared_state_updated` y mantiene invariantes.
- **Coordinación por composición.** Mensajería entre owners y delegación como
  tool cubren necesidades distintas. Elegirlas por el flujo y sus garantías,
  sin mantener la delegación como una API de segunda categoría.
- **Eventos como contrato de UI.** Phoenix no es requerido: el contrato son
  eventos tipados sobre PubSub. LiveView es un adaptador más.
- **Store persiste snapshots, no procesos vivos.** No se incluye el modelo vivo,
  pids ni closures de tools. Se persisten ids, history, usage, metadata y datos
  rehidratables con una plantilla confiable. JSON rechaza valores opacos, pero
  no detecta ni redacta secretos que la app haya introducido como strings.
- **Backpressure antes que magia.** `send_message/3` debe devolver `:busy` o
  `:queue_full` de forma explícita. Las colas infinitas son un bug de producto.
- **El run pertenece al Server.** Un guardián por ejecución monitoriza al dueño
  y al worker; al morir el Server cancela el run incluso ante `:kill`, y termina
  al completar, abortar o fallar el worker. La cancelación es asíncrona y no
  revierte efectos externos ni alcanza procesos desligados creados por la app.
  Los permisos, aprobación y estimador de coste se conservan también en cola;
  el Server sigue controlando los identificadores internos y el canal de eventos.
- **Un único contrato de schema basado en Ecto.** Se prioriza la mantenibilidad
  a largo plazo frente a conservar dos ramas para una discrepancia entre el
  schema generado y su changeset. `OutputSchema.json_schema/1` conserva su firma
  original; no se añaden modos, opciones ni campos al agente. Los requeridos
  declarados se respetan incluso vacíos. Los opcionales admiten nulo sin debilitar
  las restricciones reflejadas; `embeds_many` sigue siendo array, nunca nulo.
  Los campos requeridos no admiten nulo, pero sus embeds pueden contener campos
  opcionales: la misma regla se aplica recursivamente a todos los niveles.
  Sin changeset se conserva el fallback que requiere todos los campos. La
  reflexión carga el módulo antes de comprobar sus callbacks para no confundir
  un módulo aún no cargado con uno sin changeset.
- **Cambio observable exige major y migración explícita.** Conservar las firmas
  y resultados no vuelve compatible el nuevo JSON Schema de `final_result`.
  La próxima publicación que lo incluya requiere una major posterior a 1.x;
  este trabajo no cambia versión ni publica. Los consumidores deben declarar
  campos obligatorios mediante `validate_required/2` (embeds con
  `cast_embed/3` y `required: true`), revisar supuestos de presencia/nulos y
  snapshots, y probar el soporte de `anyOf` y las restricciones strict del
  backend real. Los tests offline solo comprueban el payload emitido. La
  reflexión sobre atributos vacíos no representa perfectamente validaciones
  custom o condicionales: el changeset real sigue siendo la autoridad final,
  con los mismos resultados de validación y mecanismo de reintentos.
- **Correcciones de contratos existentes, no nuevos defaults.** El reenvío de
  permisos, aprobación y estimador del Server corrige opciones ya soportadas por
  el run; la cancelación del worker restaura su pertenencia al Server. OpenAIChat
  reenvía el `extra` ya existente para opciones de proveedor (razonamiento o
  selección de herramienta), pero reserva modelo, mensajes, herramientas y modo
  de streaming; los ajustes tipados explícitos prevalecen. Omitir esas opciones
  o dejar `extra` vacío conserva los defaults previos. Las opciones suministradas
  dejan de ignorarse; los runs huérfanos dejan de continuar en segundo plano.
- **Sin motor de graphs genérico al inicio.** La Session + TurnPolicy cubre el
  caso de uso sin la complejidad de un `pydantic-graph` completo. Se evaluará
  si un dominio lo justifica.
- **Conformidad explícita por provider.** Validación local y restricciones strict
  del backend son contratos distintos. No anunciar strict por defecto ni forzar
  tool_choice sin que el adapter lo implemente y su aceptación esté verificada.

### 8.1. C2.1: admisión de tools ante permisos inválidos (2026-09-09)

Primera corrección acotada durante C0, antes de la revisión transversal completa
de C1. Se aplica la excepción del plan para defectos urgentes reproducidos.

- **Problema demostrado:** `new!(default: :approve)` acepta una acción que no
  pertenece a `:allow | :ask | :deny`. `resolve/3` la conserva y el loop solo
  bloquea `:deny`, por lo que ejecuta la tool. Un typo en `:default`/`:rules` se
  ignora y un callback `:approve` no invocable deja pasar `:ask`. El probe de C0
  registró un efecto con acción inválida; las nuevas regresiones dieron 8 fallos.
- **Beneficio general:** una configuración inválida no amplía accidentalmente la
  autoridad de una herramienta, tanto en one-shot como mediante Server.
- **Decisión:** `Permissions.new!/1` valida opciones, forma de reglas y acciones;
  rechaza entradas inválidas con `ArgumentError`. `decide/2` convierte una acción
  seleccionada desconocida en `:deny`; `resolve/3` solo autoriza `:allow` o un
  callback de aridad 1 que devuelve exactamente `:approve`. El loop requiere
  autorización positiva `:allow`, no solamente ausencia de `:deny`.
- **Alternativas:** validar solo el constructor deja expuestos structs públicos
  construidos/modificados directamente; corregir solo el loop oculta typos de
  configuración. Cambiar el default válido a `:deny` ampliaría la ruptura a todos
  los consumidores y no es necesario para este defecto.
- **Impacto/migración:** las configuraciones válidas conservan defaults, orden y
  globs; sin permisos se mantiene `:allow`. Corregir nombres de opciones y usar
  acciones átomo válidas. `:approve` es un retorno del callback, nunca una acción
  de regla/default. Las entradas inválidas antes aceptadas o fallidas con otra
  excepción ahora se rechazan/deniegan explícitamente. No cambia la forma del
  resultado de un run, sus eventos o snapshots; no se añade modo de compatibilidad.
- **Verificación:** nueve tests nuevos, incluidos constructor/resolución y contador
  de efectos en core/Server. Suite offline: 319 correctos, 28 excluidos; compilación
  forzada de 52 archivos con warnings como errores correcta. El probe pasa de un
  efecto a cero. No se atribuye a esta corrección la
  herencia de autoridad de delegados, la paridad de streaming ni un sandbox.
- **Salida estable:** C2.1 cerrada con sus regresiones; C1 y el resto de C2 siguen
  abiertos. Se registra como corrección de entradas fuera del contrato tipado,
  sin alterar defaults válidos. El paquete conjunto sigue requiriendo una major
  por los cambios de schema ya documentados; esta unidad no cambia la versión.

### 8.2. C1/C2: validación local de schemas de tools (2026-09-09)

El autor delega las decisiones técnicas y la implementación al coordinador de
Orca; los contratos se documentan y revisan independientemente antes del cierre.
Decisión implementada y comprobada en el primer gate offline; el cierre final y
sus límites se registran en ROADMAP:

- **Problema:** C0 demuestra que un argumento `"bad"` ejecuta una tool cuyo schema
  exige un entero. Publicar el schema al proveedor no valida el efecto local.
- **Decisión:** usar JSV 0.22.x como validador JSON Schema, detrás de helpers de
  `ExAgent.Tool`, sin exponer sus errores o structs como contrato público. Compilar
  una vez y reutilizar el validador cuando no cambie el schema; rechazar schemas
  inválidos antes de invocar tools. El core conectará la preparación al comienzo
  del run, antes de solicitudes al modelo, y la validación a cada invocación.
- **Entrada:** aceptar keys de mapa átomo/binario de las APIs existentes, comparar
  su representación JSON sin colisiones y conservar los argumentos originales
  para la closure. No convertir strings numéricos, crear átomos, aplicar defaults
  ni ejecutar casts. Rechazar valores no JSON y claves ambiguas átomo/binario.
- **Frontera del schema:** usar resolvers locales/embebidos, sin HTTP/file resolver;
  impedir refs a módulos y extensiones de casting ejecutables de JSV antes de
  compilar. Esto también afecta schemas recibidos por MCP. Debe comprobarse con
  pruebas que ninguna función local es llamada durante validación de un schema
  no confiable. Un schema inseguro/incompatible se rechaza, nunca se debilita.
- **Resultado:** comprobar serialización JSON antes de incorporar un tool return;
  no agregar un segundo sistema de output schema ni exigir Ecto para cada tool.
  El output estructurado final conserva Ecto como autoridad.
- **Alternativas:** escribir un validador parcial propio crea semánticas incompletas
  y deuda de mantenimiento; confiar en el proveedor mantiene el defecto; Ecto
  exclusivamente no cubre schemas externos de MCP. JSV requiere Elixir ~> 1.15,
  compatible con el mínimo ~> 1.17 declarado aquí. Se acepta una dependencia local
  justificada; no otro runtime de agentes.
- **Impacto/migración:** argumentos antes aceptados fuera de schema y resultados
  no serializables dejan de ejecutarse/aceptarse silenciosamente. Revisar schemas,
  claves y datos en tools manuales, macros y MCP; declaraciones válidas conservan
  el callable. Este cambio observable pertenece a la major pendiente y debe tener
  una única semántica, no un flag permanente para desactivar validación.
- **Revisión y evidencia:** un spike inicial usó 0.20; se adoptó 0.22 por los fixes
  upstream de recursión/regex. Cinco hallazgos independientes se reprodujeron en
  ambas versiones y se corrigieron; 25 regresiones Tool pasaron aisladamente y
  el primer gate conjunto dio 516 tests correctos, 28 excluidos. Incluyen controles
  positivos de callbacks JSV y cero invocaciones a través de la frontera segura.
  Fuentes: [JSV](https://hexdocs.pm/jsv/0.22.0/JSV.html) y
  [resolvers](https://hexdocs.pm/jsv/0.22.0/resolvers.html).
- **Correcciones acotadas:** mediante la extensión pública de vocabularios se
  corrigen igualdad numérica recursiva de uniqueItems y longitud por puntos de
  código Unicode; los demás keywords se delegan a JSV. Retirar ese adaptador
  cuando upstream pase las mismas regresiones. Para un resultado binario basta
  comprobar UTF-8, ya que Jason lo codifica como una sola cadena. Comillas,
  saltos y controles se escapan al serializar. Para los demás valores se
  comprueban los bytes codificados con objetos ordenados para detectar JSON
  inválido o claves duplicadas, incluso en Fragment, conservando el valor original.
- **Límites explícitos:** se admite un único dialecto efectivo draft7 o 2020-12
  por documento; mezcla de dialectos se rechaza, no se interpreta como el padre.
  El preflight de referencias es conservador entre recursos. Defaults inertes se
  omiten sólo de la proyección privada de build para evitar que JSV los escanee
  como schemas, pero los referenciados se conservan íntegros y pueden mantener
  restricciones upstream. No se cambia el schema publicado ni se aplican defaults
  a argumentos. Validar un encoder no garantiza que un encoder con estado repita
  los mismos bytes en otra llamada; callbacks locales no están en un sandbox.

### 8.3. C1: ejecución, errores y recuperación coherentes (2026-09-09)

Decisiones técnicas del coordinador bajo la autonomía delegada por el autor,
contrastadas por dos workers Astra de diseño. Implementación y aceptación se
registran aparte. El primer gate C2-C5 pasó 516 tests offline y las siete
reproducciones C0; revisión final y mediciones posteriores siguen en ROADMAP.

**Problemas y beneficio.** C0 reproduce seis gaps todavía abiertos entre tools,
streaming, delegación y persistencia. Una misma ejecución debe conservar output,
historial, estado Model y uso aunque falle o se consuma como stream. La recuperación
de conversación no debe confundirse con replay seguro de efectos externos.

1. **Definición y runtime.** `%ExAgent{}` es definición reutilizable; run es una
   ejecución; Server es owner opcional de conversación; Session coordina roster,
   policy y shared_state. Delegación como tool y procesos supervisados son
   composiciones compatibles, no una jerarquía de superioridad entre lenguajes.
2. **Error con progreso.** Mantener `{:ok, result}` / `{:error, reason}` en la
   frontera, usando `%ExAgent.RunError{reason: causa, partial: result}` para fallos
   operacionales del loop. Conservar los campos de éxito y añadir identidad/status
   y completitud de uso donde haga falta. El parcial lleva último historial/modelo
   confirmados; texto incompleto de una request queda separado, no como respuesta
   ejecutable. La causa mantiene las categorías anteriores, sin otro modo legacy.
3. **Un loop.** `run/3`, `run/3` con `stream_text: true` y `run_stream/3` comparten
   validación, hooks, límites, tools y finalización. El stream público conserva
   `{:delta, text}` y `{:result, result_completo}` en éxito; en fallo emite un único
   `{:error, RunError}`, nunca otro pseudoresultado exitoso. Deltas son provisionales
   de todas las requests; output proviene del resultado final validado.
4. **Model streaming.** Los adapters devuelven deltas y un terminal
   `{:response, response, final_model}` o error. El dispatcher difiere la llamada
   hasta consumir; ausencia de terminal es error, no éxito vacío. Todos los
   adapters propios migran juntos; los custom tienen una migración explícita.
   Un puente bajo demanda posee worker/transporte y los cancela al detenerse o
   morir el consumidor. Cada enumeración es una nueva ejecución. Suspensión sin
   halt y transporte push requieren límites explícitos, no promesas de detección
   automática de abandono ni de backpressure por usar Enumerable.
5. **Tools y efectos.** Resolver nombre/argumentos efectivos después del hook
   previo; identidad no puede mutar. Aplicar schema y permisos a esa misma tool.
   Recoger todos los outcomes del batch antes de decidir fallo y preservar cada
   resultado/uso. ToolReturn añade estado legible por máquina, incluyendo denied,
   validation_error, failed, unknown y not_executed. Validación y ModelRetry
   explícito pueden pedir corrección; una excepción/timeout de ejecución no
   provoca retry automático de un efecto incierto. Toda llamada de una respuesta
   completa obtiene resolución; la ausencia de resultado no demuestra rollback.
6. **Árbol de ejecución.** La delegación del framework comparte una admisión
   serializada de requests/tools y consumo reconciliado por identidad, con
   restricciones locales adicionales. Políticas descendientes se intersectan:
   una regla hija no elimina deny/ask del padre. `max_steps` sigue siendo local;
   los límites de request del scope abarcan el árbol. Tokens/coste son consumo
   conocido y pueden sobrepasarse por operaciones en vuelo; sin estimador no
   se puede tratar un presupuesto monetario como coste cero. No sumar dos veces
   usage del delegado. IO o llamadas fuera del scope hechas por la app no se
   contabilizan ni restringen mágicamente.
7. **Historial y contexto.** Historial autoritativo conserva eventos de conversación;
   compactación produce proyección para la request, preservando instrucciones y
   parejas call/result. `new_messages` es sufijo real. No ejecutar tool calls de
   una respuesta truncada ni reejecutarlas al restaurar el historial.
8. **ACK y Store opt-in.** Sin Store, confirmación terminal es de memoria. Con Store,
   chat/transición confirma éxito después de save `:ok` de la revisión completa;
   la admisión async sigue siendo cola volátil. Fallo save conserva estado/output
   y devuelve `%ExAgent.CheckpointError{operation, reason, result, revision}`.
   Mientras esa revisión esté sucia, nuevas mutaciones se bloquean; `checkpoint/1`
   reintenta sólo guardar, no tools/model/change_fn. Read/health siguen disponibles
   si el adapter no bloquea. Save síncrono bloqueado no se convierte en durable
   por matarlo; el timeout de IO corresponde inicialmente al adapter.
9. **Terminal runtime.** Server integra progreso de éxito/error, intenta checkpoint
   y emite un terminal propio, sin duplicar el terminal temprano del core. Preserva
   output JSON y Usage.details sin serializar el modelo vivo en PubSub. Abort vs
   resultado se resuelve por el primer mensaje decisivo del owner; late events no
   contaminan el siguiente run. Emisión única del owner vivo no garantiza entrega
   a cada suscriptor ni terminal después de su muerte.
10. **Restore y Session.** Sólo not_found permite arrancar nuevo. Snapshot inválido,
    futuro, id/policy incorrectos o error de load fallan explícitamente sin
    sobrescribir datos buenos. Escribir formato revisado y leer v1 válido mediante
    migración acotada para consumidores 1.x. Policy se reconstruye sólo desde el
    módulo confiable configurado, no elegido por bytes persistidos. Session guarda
    una transición completa por take_turn; join repetido actualiza ref/metadata
    sin duplicar roster; cambios de kind se rechazan. Paused sin actor se resuelve
    al resume; done/closed no resucitan por join. Handoff usa callback explícito
    de policy, conservando cursor; custom sin soporte devuelve error sin mutar.
11. **MCP.** Pending tiene timer y monitor del caller; response/error/timeout/death
    cierran una sola vez y limpian recursos. Timeout retorna error, no replay;
    transporte cerrado vacía pending y no vuelve ready por respuestas tardías.
    La cancelación local no afirma que el servidor remoto haya revertido el efecto.
    En stdio, el cliente responde al `ping` del servidor durante el handshake y la
    sesión con el ID recibido y un resultado vacío. Las peticiones locales con
    ese mismo ID siguen esperando su propia respuesta y conservan su plazo.
    En herramientas descubiertas por MCP, un timeout del cliente o el cierre de
    stdio (EOF, salida del proceso o del puerto) con una llamada pendiente deja
    el resultado `:unknown`. El servidor puede haber ejecutado el efecto antes
    de perderse la respuesta. La continuación conserva esa incertidumbre para
    que el host pueda reconciliarla.
    El mismo criterio se aplica cuando el cliente cierra stdio por un fallo
    de framing o del ACK de ping. Solo quedan inciertas las peticiones enviadas
    sin respuesta. Si falla el ACK, el cliente entrega las respuestas completas
    ya enmarcadas en ese bloque antes de cerrar, igual que entrega el prefijo
    válido antes de un frame sobredimensionado. El primer fallo interrumpe las
    escrituras de ACK y conserva la prioridad de error durante el handshake.
    Un fallo al escribir la petición propia conserva `:failed`.
    La sonda con un puerto real dejó un recibo antes del frame sobredimensionado.
    Distinguir por el contexto de escritura evita tratar igual un fallo del ACK
    y uno de la petición. Las APIs directas siguen devolviendo la causa original.

**Alternativas descartadas:** conservar el loop textual separado, añadir un flag
permanente para resultados parciales, sumar límites después de fan-out, fusionar
globs con last-match para herencia y ocultar save fallido con ACK positivo. Tampoco
se añade un motor universal de workflows o exactly-once para resolver estos casos.

**Impacto/migración:** major conjunta para patrones de error (`error.reason` y
`error.partial`), terminal de adapters custom, semántica agentic del stream,
retries explícitos de tools, autoridad descendiente, ACK con Store y snapshots.
Los callers de checkpoint fallido deben usar `checkpoint/1`, no repetir el prompt
o change_fn; las apps siguen siendo responsables de la idempotencia externa.
Runtime y modelos vivos pueden contener credenciales y nunca se vuelcan completos
en snapshots/trazas. El lector v1 responde a datos reales 1.x y se retirará sólo
con una deprecación futura anunciada; no es un segundo modo de ejecución.

**Aceptación:** regresiones de los probes C0, paridad sync/stream, batches con
éxitos y fallos, cancelación/owner death, competencia por presupuesto, restore
inválido y Store fallido con retry de save sin repetir efectos; revisión Astra
independiente y suite offline. Provider/Store reales y comparación OTel se
verifican por separado. No cambiar versión ni publicar durante esta ejecución.

### 8.4. C3: consolidar adapters propios antes de adoptar ReqLLM

Evaluación acotada el 2026-09-09: ReqLLM proporciona streams de eventos, metadata
separada y cierre explícito mediante StreamResponse. Es una opción válida para
un adaptador futuro, pero no elimina el trabajo de traducir mensajes, uso,
errores y ownership al contrato de ExAgent.

El inventario read-only confirma un consumidor concreto: WhoamAI usa directamente
`OpenAIChat.Config`, `encode_tools/1`, `to_openai_messages/1` y `parse_body/2` dentro
de un adapter que reserva/liquida coste antes de validar output y desactiva retries
HTTP. Dragonex usa OpenRouter y el adapter OpenCode de los commits remotos.

**Decisión de este ciclo:** conservar y consolidar estos adapters y helpers
públicos, incorporar manualmente el adapter OpenCode ya existente sin bump/merge
y corregir el transporte/ensamblado streaming bajo la nueva frontera Model.
Adoptar ReqLLM ahora introduciría a la vez otro contrato de transporte, stream y
metadata sin prueba de equivalencia de esos consumidores. No se duplica un
segundo backend ReqLLM especulativo ni se declara incompatible la biblioteca:
su adopción se reabre con un adaptador estrecho y evidencia que reduzca realmente
responsabilidad propia sin perder contratos.

La comparación fue de documentación/API y consumidores, no un benchmark o una
aceptación de ReqLLM en ExAgent. La primera implementación C3 debe verificar
laziness, cancelación, consumo lento, límites en bytes y framing SSE/JSON de los
adapters actuales. Fuentes: [host integration](https://github.com/agentjido/req_llm/blob/main/guides/host-integration.md)
y [stream migration](https://github.com/agentjido/req_llm/blob/main/guides/streaming-migration.md).

### 8.5. C3: mínimos del decoder HTTP (2026-09-09)

Al cerrar documentación, Hex señaló advisories en los locks heredados de Mint
1.9.0 y HPAX 1.0.3. Son relevantes para el transporte, no una advertencia genérica:
Mint acumulaba un chunk HTTP completo antes de entregarlo al callback, haciendo
ineficaz el límite de bytes de ExAgent durante un chunk enorme sin terminar.

**Reproducción:** un servidor TCP local anuncia un chunk de 256 MiB y entrega
sólo 128 bytes. Con límite de respuesta 64 bytes, Mint 1.9.0 acaba en timeout,
no en el límite de ExAgent. No se generan grandes asignaciones para probarlo.

**Decisión:** exigir Mint >=1.10 y HPAX >=1.0.4 dentro de sus rangos 1.x, además
de Req/Finch, y actualizar esos locks. Un lock local no protege consumidores de
Hex, por lo que el mínimo debe estar en el manifiesto. Sin overrides ni fork.
Estas versiones incluyen límites/streaming de chunks y correcciones de parser
HTTP/HPACK necesarias antes del callback. Restricciones de aplicación más bajas
deben actualizarse; es parte de la major pendiente.

La dependencia Postgrex sólo de tests se actualiza a 0.22.4 para retirar los
advisories de stream/comments y Notifications del entorno de desarrollo. Esas
funciones no se usan en Store; no se afirma explotación ni se añade SQL al core.
La aceptación de Postgres real continúa pendiente.

**Verificación:** regresión TCP anterior, suite/matriz offline y construcción de
docs después del cambio. Fuentes:
[chunks](https://api.osv.dev/v1/vulns/EEF-CVE-2026-56810),
[líneas HTTP](https://api.osv.dev/v1/vulns/EEF-CVE-2026-82728),
[HPACK](https://api.osv.dev/v1/vulns/EEF-CVE-2026-58226).

### 8.6. C6: observabilidad opcional y frontera de exportación (2026-09-09)

Decisión técnica del coordinador bajo la delegación del autor. Implementación
neutral verificada offline; aceptación y límites en ROADMAP y ACTION_PLAN9.
Esta decisión no selecciona una plataforma ni certifica un backend externo.

- **Problema demostrado:** `Telemetry` conserva cuatro fronteras históricas y
  `RunEvent` es un canal explícito de estado rico. Ninguno permite por sí solo
  reconstruir spans de requests, delegaciones y checkpoints con contexto entre
  procesos. Exportar indiscriminadamente eventos/resultados expondría contenido
  y objetos runtime que pueden contener credenciales.
- **Beneficio general:** correlacionar operaciones de una app BEAM mediante OTel
  nativo, conservando el mismo core y permitiendo cambiar el transporte/destino
  sin incorporar una plataforma de observabilidad a la biblioteca.
- **Contrato aditivo elegido:** configuración `observability:` opt-in mediante
  `ExAgent.Observability.OpenTelemetry.new/1`; aplicación a definición/run y
  runtime opcional. La aplicación configura API/SDK, tracer provider, recurso y
  exporter. ExAgent no reemplaza el tracer global ni instala servicios. Contexto
  explícito efímero en límites de Tasks, GenServers y colas; siempre restaurar el
  contexto del proceso al acabar la operación. No persistir contexto en snapshots.
- **Fronteras:** un span por run/request/tool/delegación/compaction/checkpoint,
  preservando identidades existentes y lazy streams. El span de generación acaba
  antes de hooks posteriores/tools. Cancelación debe cerrar operaciones poseídas
  sin depender exclusivamente del `after` de un proceso que puede morir por kill.
  No spans por token ni uno que cubra toda la vida de un Server.
- **Uso:** `gen_ai.usage.*` corresponde a cada request, con cache cuando existe.
  Totales inclusivos del árbol quedan bajo atributos propios diferenciados; no
  volver a sumarlos como otra generación. Coste es el ya observado/reconciliado,
  sin reinvocar el estimador ni fabricar cero cuando es desconocido. Sampling no
  convierte la traza en un ledger. El perfil GenAI propio se versiona y referencia
  una revisión externa concreta, pues esas convenciones son mutables.
- **Privacidad:** contenido desactivado por defecto. El opt-in requiere redactor
  explícito fail-closed y límites previos a atributos/exportación. No volcar model,
  deps, configuración, claves, metadata arbitraria o errores crudos; emplear la
  proyección segura de categorías. No copiar baggage como atributos. El redactor
  no autoriza exportar razonamiento oculto o datos que el proveedor no devuelve.
- **Operación:** exportar fuera del run, con admisión acotada y descarte/fallo
  observable. La auditoría del SDK1.7.0 confirmó que su BSP comprueba
  `max_queue_size` periódicamente, sin cota dura ni contadores de las pérdidas
  requeridas, y no limita el tamaño de cada batch. Se implementa por ello
  `ExAgent.Observability.BoundedProcessor`, extensión opt-in del behaviour público,
  conservando tracer/exporter nativos y elección de provider en la app. La cota
  incluye spans pendientes/en vuelo; cantidad de spans no equivale a bytes de
  un exporter arbitrario. Un `force_flush` asíncrono no es ACK de recepción.
- **Alternativas:** exportar todo PubSub o hacer HTTP desde telemetry mezcla
  contratos, privacidad y latencia; fijar un SDK de Langfuse/Opik acopla el core.
  Duplicar permanentemente el runtime de tracing carece de justificación: preferir
  la API nativa y extensiones acotadas sólo para gaps comprobados.
- **Impacto/migración:** opt-in aditivo, sin nuevos defaults de ejecución ni formatos
  de snapshot. La app aporta sus dependencias/configuración de observabilidad y
  decide qué contenido redactado permite. La major pendiente por C1-C5 permanece;
  esta unidad no cambia versión ni publica. Producto/datasets/scores/prompts y la
  migración de históricos quedan separados del transporte OTLP.
- **Verificación prevista:** exporter local, árbol/IDs, error/retry/cancelación,
  tools paralelas y delegado, checkpoint confirmado/fallido, aislamiento entre
  requests, secretos sintéticos, exporter lento/caído, saturación y overhead.
  La comparación API/UI de Langfuse/Opik exige acceso autorizado y el mismo
  escenario; no se cierra ese gate con HTTP200 ni con tests offline.

Cortes auditados: API1.5.0/SDK1.7.0/exporter1.10.0 en
[`9f0511e`](https://github.com/open-telemetry/opentelemetry-erlang/tree/9f0511e705f18e4b3cc1767b42367ba49e02455a).
Perfil GenAI contra
[`b5d8440`](https://github.com/open-telemetry/semantic-conventions-genai/tree/b5d8440f6f126738fd50f927752cd669772c517b),
que usa `cache_write.input_tokens` y todavía no publica schema URL. No emitir
simultáneamente la denominación antigua para fingir compatibilidad. La omisión
de uso GenAI agregado en run es una decisión de este perfil, no una prohibición
normativa de OTel. La auditoría identificó además metadata Logger residual tras
`otel_ctx.detach`; restaurar también esas claves, preservando metadata ajena.
Los errores retornados por exporters y una respuesta OTLP exitosa no demuestran
recepción durable ni ausencia de rechazos parciales. Processors/exporters ajenos
aportados por la app conservan sus propias garantías de I/O, logging y cleanup.

### 8.7. C6: integración opcional, terminación y límites de privacidad

La primera implementación compiló 72 archivos y pasó 27 tests focales tras corregir
dos fixtures. Dos revisores Astra frescos identificaron fronteras adicionales;
sus fixes pasaron la aceptación final: 579 tests correctos y 28 excluidos en ambos
runtimes, tres consumidores limpios y el probe determinista R3. ACTION_PLAN9
conserva comandos, semillas y límites; la comparación externa permanece pendiente.

- **Compilación opcional, problema demostrado:** un consumidor temporal con API y
  SDK propios compila ExAgent antes del SDK; el processor queda permanentemente
  `sdk_unavailable` por su selección de record en compilación. Los consumidores
  sin SDK también revelaron un warning de acceso a un tuple inválido en la rama
  ausente. **Decisión:** declarar SDK opcional y `runtime: false` en todos los
  entornos, en lugar de sólo en tests, y compilar una rama ausente correcta. La
  arista garantiza el orden cuando la app aporta SDK sin imponerlo al consumidor
  básico ni arrancarlo globalmente. Forzar manualmente recompilaciones en la app
  es un workaround frágil, no la configuración pública. Verificar tres consumidores:
  sin OTel, API sola y SDK nativo, además del proyecto raíz.
- **Ownership y flush:** la reproducción aislada mostró que un exporter que
  atrapa exits conserva el worker y su ETS tras matar al manager. Es un proceso
  propio, no un hijo desligado de terceros: requiere vigilancia independiente de
  callbacks. Una barrera de scheduling en copia en memoria reprodujo la pérdida
  de flush entre selección vacía y reset del bit. Corregir esa sincronización sin
  convertir cada span/flush en otro payload ilimitado. Mantener descarte sin replay,
  capacidad en vuelo y contadores diagnósticos, no una promesa de recepción durable.
- **Terminal sintetizado:** el progreso previo a admitir una request puede decir
  completo/coste cero conocido. Al abortar o perder el worker, el Server no puede
  certificar que ese subtotal siga completo. Corregir conservadoramente el terminal
  sintetizado, preservando subtotales conocidos y sin reinvocar el estimador, para
  que retorno, Event y traza expresen la misma incertidumbre. Los parciales recibidos
  normalmente del core conservan su información confirmada. Una divergencia sólo
  en la traza ocultaría el problema a otros consumidores. Es un ajuste observable
  de completitud de la major pendiente; nunca interpretar un subtotal parcial como
  factura final ni cero consumo por falta de informe.
- **Contexto y contenido:** restaurar Logger al salir no basta si el contexto
  adjuntado está vacío: las claves propias previas también deben desaparecer
  durante el callback. Preservar metadata ajena. Los enteros arbitrariamente grandes
  no pueden consumir un presupuesto fijo de 16 bytes antes del redactor; verificar
  admisión escalar realmente acotada, con casos pequeños y controles positivos,
  sin alterar la validación de tools ni aplicar coerción.
- **Credenciales y bootstrap:** el SDK/OTP guarda los argumentos originales del
  child spec antes de entrar en el processor; puede imprimirlos en informes de
  supervisión. `format_status` propio no elimina esa copia. El contrato exige
  opciones de bootstrap no secretas y resolver credenciales dentro del exporter
  desde entorno/configuración de app. La receta OTLP usa opciones vacías y headers
  externos a `processors:`. No se introduce un filtro Logger global ni un detector
  ficticio de secretos arbitrarios; se documenta y prueba la frontera concreta.

**Migración y beneficio:** ninguna dependencia de tracing/SQL es obligatoria y no
se cambia el provider global. Las aplicaciones que opten por OTel reciben un orden
de compilación fiable y una configuración de credenciales explícita; las que
consumen cancelaciones deben respetar completitud desconocida. No cambian schemas,
historial ni snapshot version. La aceptación incluye regresiones de las fronteras,
matriz offline y ejemplos, con límites externos separados en ROADMAP/ACTION_PLAN.
El processor custom se justifica por gaps concretos del SDK 1.7; reconsiderarlo si
upstream ofrece admisión/counters/lifecycle equivalentes y pasa estas regresiones,
con migración/deprecación en vez de mantener dos implementaciones por inercia.

### 8.8. N01–N03: native OTLP acceptance and lifecycle ownership (2026-09-09)

- **Demonstrated problem:** real exporter1.10/SDK1.7/API1.5 loopback tests show
  boolean attributes converted into strings, successful `partial_success` bodies
  ignored, and native HTTP profiles retained after normal shutdown. A processor
  timeout kills its own exporter worker but does not cancel the native TCP request.
  Stopping the profile alone also leaves the active OTP29 handler/socket alive.
- **Decision/general benefit:** persist local wire/failure/lifecycle probes using
  the official protobuf codec, with explicit callback counters and ownership
  barriers. The exporter is test-only; host applications still select and own
  their transport. Qualify the HTTP recipe rather than claim cleanup or faithful
  delivery from a green HTTP status. OBSERVABILITY7 records the measured contract.
- **Alternatives:** a global before/after profile diff cannot establish ownership
  in a concurrent application. Private PID-derived names, killing shared inets,
  a vendor patch or a second OTLP client would hide ownership defects and expand
  this framework's responsibilities. A bounded disposable-VM diagnostic cancels
  observed requests before removing its own profiles, but cannot reclaim atoms
  or serve as a universal application adapter.
- **Observable impact/migration:** no new production API, snapshot or ledger
  semantics. `exported` means successful exporter callback, not remote accepted
  spans; the observed native exporter cannot report OTLP partial rejection through
  that callback. Consumers of the preview must not infer network cancellation from
  processor timeout/shutdown. General HTTP lifecycle needs upstream fixes or an
  independently accepted isolated exporter boundary. The pending major remains
  unversioned/unpublished; no new compatibility mode is introduced.
- **Verification:** four compiled isolated-VM tests pass (seed576860); initial
  integrated native gate583/28, seed280424. Seven error cases count actual model
  calls/effects and use a blocked real HTTP request as causal barrier. Three direct
  and three processor lifecycle cycles preserve unrelated/default profiles and
  distinguish native atoms/resources from seven tracked ExAgent-owned processes.
  This closes local characterization, not general native cleanup, gRPC or platform
  API/UI acceptance. Independent review and later night gates are in ACTION_PLAN10.

### 8.9. N06: optional SDK compilation on the declared minimum

The frozen-package matrix on Elixir1.17.3/OTP27.3.4.17 reproduced a compiler warning
in `BoundedProcessor.start_link/1` only when SDK records were absent. Its constant
`with` match was tolerated by newer compilers. Consumer-level warnings-as-errors
did not retrospectively reject dependency compilation, so acceptance now checks
that phase's warnings explicitly.

The initial private-helper fix passed 36 minimum-runtime consumer contracts, but
N18's clean Elixir1.20 consumer inferred that helper's constant false return and
reported another impossible `with` match. Final selection therefore happens at
compile time around `start_link/1` itself: absent SDK returns `sdk_unavailable`,
while the SDK-present branch retains the original validation/start path. Its
private validation/default helpers are compiled only where reachable, avoiding
unused-code warnings in older compilers. Loading SDK later still cannot bypass
missing compiled records. There is only one active SDK lifecycle implementation.

Suppressing diagnostics, runtime-only availability and disguising a constant to
evade compiler inference were rejected. No API/default/migration/minimum change
is needed. Isolated actual compilation has zero diagnostics on1.17 and1.20, and
the SDK-present processor passes16 tests; N18 repeats the real TAR consumer matrix
after this final change. Earlier595/28 and the initial TAR are historical gates,
not the final matrix. Detailed red/green evidence remains in ACTION_PLAN10.

### 8.10. Auditoría de testing: fidelidad de IDs en mensajes (2026-09-10)

- **Problema demostrado:** un roundtrip público `Message.to_json/from_json` pierde
  los IDs no nulos de `Part.Text` y `Part.Thinking`, aunque conserva contenido y
  firma. Las fixtures anteriores de igualdad usaban `id: nil` y no discriminaban
  esa pérdida. La reproducción sobre BEAM del baseline devuelve error con IDs
  sintéticos distintos; se trata de un defecto del codec, además del gap del test.
- **Decisión y beneficio general:** conservar esos IDs como campos opcionales en
  el codec. El lector admite datos anteriores sin ID y el escritor no añade una
  key nula a los mensajes que no lo tienen. La identidad suministrada por un
  adapter/consumidor sobrevive a la persistencia y reanudación del historial.
- **Alternativas:** rebajar «lossless» a comparar sólo longitudes/IDs nulos oculta
  pérdida de datos públicos. Un codec paralelo o una nueva versión completa de
  snapshot para un campo opcional no aporta una frontera necesaria aquí.
- **Impacto y migración:** cambia el JSON emitido sólo cuando existe ese ID;
  lectores anteriores lo ignoraban. Leer snapshots antiguos sigue produciendo
  `nil` donde no se guardó un ID; no se reconstruyen IDs perdidos. No cambia la
  omisión documentada de `ToolReturn.usage`, el modelo vivo ni snapshot v2.
  El conjunto de consolidación sigue destinado a una major; no se cambia versión
  ni se publica durante la auditoría.
- **Verificación:** reproducción negativa antes del fix; regresión con igualdad
  de conversación y JSON crudo, IDs distintos, contenido/firma y datos legacy sin
  ID. La aceptación compilada y revisión independiente se registran en
  [auditoría de testing](../development/testing-audit.md).

### 8.11. Auditoría: preservar datos antes de validar/admitir (2026-09-10)

**Problema demostrado.** La auditoría readonly encontró cuatro fronteras sin
oráculo equivalente. Reproducciones offline sobre el baseline compilado usan
adapters Req sintéticos, schema público validado por JSV/Ecto, JSON-RPC MCP local
y callbacks de delegación que consumen sus datos. Los 45 casos temporales producen
24 controles correctos y 21 fallos; son cuatro familias de defectos, no 21 bugs.

| Frontera | Observación negativa | Decisión autorizada |
|---|---|---|
| Usage de OpenAI/Anthropic | Omitir un contador o enviar usage vacío se transforma en cero, complete/known; bajo presupuesto se ejecutan una tool y una segunda request. | Conservar `nil` por dimensión no reportada, tanto omitida como explícitamente nula. Cero explícito sigue siendo conocido; el scope conserva subtotales y decide admisión con sus flags. No inferir consumo desde total/cache. |
| Reflexión OutputSchema | Enum integer/boolean se convierte en strings; exclusión deja pasar valores prohibidos, arrays reciben minLength/maxLength y `is` se omite. | Conservar tipos JSON nativos, mantener mapeo de enums átomo a string y aplicar minItems/maxItems a arrays, minLength/maxLength a strings, incluido `is`. |
| MCP → Tool | `inputSchema: false` y su alias se sustituyen por object permisivo, produciendo `tools/call`. | Seleccionar por presencia, con nombre estándar prioritario; conservar `false` para la frontera Tool que ya soporta schemas booleanos. Fallback sólo cuando faltan ambas keys; datos presentes incompatibles no se vuelven permisivos. |
| Delegación | El builder recibe contexto/args correctos, pero una key átomo válida se busca dos veces como string y el hijo recibe prompt vacío. | Buscar la key JSON equivalente ya presente, sin crear átomos ni alterar los args originales del builder; conservar rechazo previo de colisiones. |

**Beneficio general y alternativas.** La biblioteca no debe perder información
antes de las fronteras que deciden permisos, coste, output y ejecución. Modificar
los fixtures para esperar cero/strings/prompt vacío ocultaría el problema;
desactivar validación, reconstruir uso hipotético o añadir modos legacy duplicaría
semánticas incorrectas. Se corrigen los adaptadores mínimos y se conserva la
responsabilidad de JSV, Ecto y ExecutionScope.

**Impacto y migración.** Usage sin una dimensión deja de certificar consumo/coste
completo y puede bloquear operaciones posteriores bajo presupuesto. Consumidores
deben respetar `usage_status`/`cost_status`, no convertir `nil` en factura cero.
Cambian los schemas emitidos para las validaciones descritas: revisar snapshots
de payload y compatibilidad del backend real. La reflexión sigue siendo aproximada
para validaciones custom/condicionales y conteos de texto distintos de JSON Schema;
no se promete equivalencia universal con un changeset. Specs MCP incompatibles
dejan de recibir defaults permisivos; la opción `prompt_arg` sigue siendo string,
y se preserva la representación átomo/string ya admitida en argumentos.

Estas correcciones pertenecen al contrato conjunto de la major pendiente; no hay
nuevo modo, versión ni publicación. No se autorizan aquí nuevos proveedores,
aprobación persistida, sandbox ni replay de efectos.

La revisión independiente reprodujo dos aristas del primer fix: `true`/`false`
como nombres de miembros Ecto.Enum son strings publicados, distintos de un field
booleano nativo; y `is`/min/max deben intersectarse, también entre llamadas de
validación, no sobrescribirse según su orden. La corrección final consulta el tipo
Ecto del field y conserva bounds acumulados, incluidas contradicciones que deben
seguir sin admitir valores. Cinco regresiones nuevas discriminan estos casos.

**Verificación exigida.** Trasladar las reproducciones a regresiones mantenibles,
incluyendo positivos de cero explícito, schemas string/object y keys string;
comprobar sync/stream, efecto remoto local observado y datos entregados al hijo.
El control MCP de casts/refs ya rechazaba correctamente y debe conservarse.
Compilación y gates integrados con warnings-as-errors, revisión fresca y límites
se registran en [la auditoría](../development/testing-audit.md). Ninguna VM directa
contra BEAM previos sustituye la aceptación compilada de los cambios.

### 8.12. Alcance de la salida pública y consumidores (2026-09-16)

El usuario decide posponer C7 y priorizar la trayectoria/mantenibilidad de ExAgent
como paquete Hex general. Dragonex y WhoamAI se adaptarán a los contratos finales,
sin condicionar esta salida. La aprobación síncrona actual permanece; no se añade
una continuación persistida ni se interpreta un snapshot como replay.

El problema de planificación es convertir necesidades de aplicaciones particulares
o funciones futuras en condiciones indefinidas para estabilizar el framework.
La decisión mantiene fronteras pequeñas y generales: se acepta el paquete con
consumidores representativos y las integraciones reales pertinentes. Adaptar primero
las apps o añadir C7 ahora ampliaría el alcance sin un requisito de esta versión.

No cambia un contrato runtime en esta unidad ni exige migración adicional. La
consolidación sigue destinada a una major; la adaptación posterior de apps deberá
seguir la guía y demostrar su propia aceptación. Los criterios y evidencias H1–H6
se mantienen en [roadmap](../development/roadmap.md) y las capacidades incluidas
en [alcance de la versión](../development/release-scope.md).

### 8.13. Dirección propia y adopción de ReqLLM (2026-09-21)

**Contexto del usuario:** las apps actuales son pruebas de concepto y no deben
condicionar el paquete. Se busca una base reutilizable para futuras aplicaciones
Elixir, con control de evolución y contratos sólidos. El usuario solicita integrar
ReqLLM y delega la valoración técnica de alternativas; no exige poseer toda la pila.

**Problema y beneficio:** mantener codecs/transporte y ampliar proveedores propios
consume esfuerzo que puede concentrarse en ejecución, tools y recuperación.
ReqLLM1.24.0 documenta una frontera estable de una interacción, dejando loop,
aprobaciones y persistencia al host. La recomendación es continuar ExAgent sobre
esa frontera, sin dependencia del runtime Jido, con extensiones de provider cuando
hagan falta. Detalle y fuentes en [dirección del paquete](../development/framework-direction.md).

**Alternativas:** Jido/AI permite adoptar una plataforma amplia; LangChain, Nous
y Ash AI son opciones reales, con distintos compromisos. La elección propia se
justifica por la API/control buscados y la separación de responsabilidades, no por
ausencia de alternativas, superioridad universal ni coste hundido de las apps.

**Impacto previsto:** un adapter ReqLLM principal bajo Model sustituirá transporte
duplicado tras aceptación. No se mantendrán dos backends generales permanentes.
Revisar mensajes/metadatos de continuación, disponibilidad del uso, retries, límites
del stream, opciones de proveedor y ownership de spans antes de fijar la migración.
Los helpers de wire publicados que se retiren requieren migración y major; las
apps del autor no imponen conservarlos. No se cambian firmas/defaults en esta unidad.

**Verificación y salida:** H3.0 en el roadmap integra y verifica todas las rutas
pertinentes, incluidas Server/Session/delegación y consumidores del paquete. La
inspección detecta diferencia de uso ausente/cero y cotas de chunks/bytes; no hay
todavía aceptación runtime del adapter. H2/H3 reales y H4/H5 aceptarán la nueva
frontera. C7 permanece diferido; una dependencia nueva no reanuda efectos.

Esta dirección supera la retención temporal de adapters de 8.4: su razón histórica
se conserva, pero deja de ser una prohibición de adopción. No se añade dependencia,
bump o publicación en la unidad de decisión.

### 8.14. Plan v2.0.0 y C7 incluido (2026-09-21)

El usuario solicita un roadmap detallado para implementación iterativa hasta v2.0.0
y, al resolver expresamente la contradicción con el alcance anterior, **elige incluir
aprobación humana persistida y continuación acotada**. R0–R9 sustituyen H1–H6/H3.0;
el aplazamiento de C7 en8.12/8.13 es histórico y deja de regir el alcance objetivo.

- **Problema:** los snapshots y la aprobación síncrona no permiten liberar el
  proceso, reiniciar y decidir después qué tool exacta ejecutar. Composición y
  providers nuevos necesitan contratos consistentes, no promesas de producción
  derivadas de un test offline o de un catálogo.
- **Beneficio general:** biblioteca propia sobre ReqLLM, capas opt-in, control de
  efectos y ejecución pausada recuperable; consumidores mínimos de varios perfiles.
  Transiciones explícitas, ownership, historia/proyección y claims son patrones
  útiles de Jido, sin una dependencia de su runtime ni copia de todo su sistema.
- **Alternativas:** conservar C7 diferido no satisface el alcance confirmado;
  guardar un callback/proceso no ofrece continuidad portable; adoptar un workflow
  engine universal amplía responsabilidades innecesariamente. Composición acotada
  y operaciones Store atómicas permiten una frontera más pequeña.
- **Impacto previsto:** nuevas capacidades Store/CAS, datos de continuación,
  estados/eventos de pausa, autoridad sobre llamada efectiva y reconciliación de
  efectos inciertos; integración ReqLLM y migración de helpers propios. R2/R4/R5
  deben fijar firmas/schemas y migraciones con evidencia antes de implementarlos.
  Este plan no publica tales contratos ni los da por terminados.
- **Límites:** no exactly-once externo, replay arbitrario, sandbox ni scheduler
  distribuido. Providers, runtime/DB y carga se cualifican por perfiles/combinaciones.
  La app sigue aportando identidad/autorización del humano e idempotencia externa.
- **Verificación:** [matriz A1–A10/G1–G6](../development/production-acceptance.md),
  gate por subunidad, revisión fresca en fronteras críticas y candidata de bytes
  identificados. Fallos de acceso dejan gate pendiente, no pase ficticio.
- **Salida:** alcance v2 y mandato de ejecución preparados. Versión nominal1.3.0
  intacta, sin implementación ni publicación en esta unidad. R9 separa candidata
  aceptada, autorización para versionar/publicar y comprobación de Hex2.0.0.

### 8.15. R1.1: frontera host Model/ReqLLM (2026-09-21)

**Problema y beneficio:** los codecs/transporte propios duplican responsabilidad
de modelos. La frontera host V1 pública de ReqLLM permite delegar una interacción
sin ceder el loop, autoridad, aprobación, validación Ecto, límites, herramientas,
persistencia ni decisión de continuar de ExAgent. R1.1 acepta la dependencia y
esa frontera; no introduce todavía un adapter ni certifica el catálogo.

**Decisión:** incorporar `req_llm ~> 1.24.0` desde Hex (referencia estable actual
1.24.0), acotando inicialmente actualizaciones a patches. Usar `ReqLLM.model/1`
con specs explícitas, `generate_text/3` o `stream_text/3`, proyecciones públicas
de `Response`, y `Context.append_tool_exchange/3`. Los callbacks Model conservan
su contrato actual; un adapter futuro devolverá datos ExAgent y modelo final,
sin persistir structs upstream ni llamar `ReqLLM.ToolCall.execute/3`.

**Alternativas:** un segundo loop Jido o backends generales permanentes duplican
ownership; un fork amplio o parsers privados contradicen el beneficio buscado.
Model custom y Test siguen siendo extensiones válidas. Los adapters actuales se
retiran sólo tras paridad de R1.7/R1.8, no por añadir esta dependencia.

**Riesgos que la instalación no resuelve:** streaming debe abrir al consumir,
elegir una sola vista y cerrar handles incluso ante halt/owner death; el watermark
de chunks no acota bytes. La probe de API pública confirmó usage ausente, parcial
con sólo completion_tokens2 y cero explícito proyectados al mismo mapa de ceros,
tanto en `Response.usage/1` como `call_metadata/1`. El criterio original de exigir
presencia fiel o bloquear R1.5 queda sustituido por8.22: métricas orientativas
con procedencia sin inventar observación ni heurística cero=desconocido.
R1.6 debe deshabilitar o contabilizar
retries de transporte y proteger auth/opciones; ExAgent sigue decidiendo cada
invocación y efecto. La probe ya demuestra que `req_http_options: [retry: false]`
no basta: upstream sustituye ese valor; `max_retries: 0` público impide nuevas
requests en el error429 probado. Las firmas/thinking/IDs se preservan en R1.3.

**Impacto y migración:** nueva dependencia obligatoria de modelos, con grafo
transitivo que debe verificarse desde consumidor; sin Jido, SQL o SDK OTel
obligatorios. ReqLLM inicia su supervisor/Finch y carga `.env` por defecto;
hosts que administran credenciales deben configurar `config :req_llm,
load_dotenv: false` antes de arrancar (así lo hacen los tests). Sin cambio de
firmas ni selección automática del nuevo backend en esta subunidad; los floors
Mint/HPAX permanecen. Nominal1.3.0 no es autorización de publicar la major.

**Mínimo efectivo:** ReqLLM1.24.0 exige `llm_db >=2026.9.3`; tanto2026.9.3
(metadata Hex) como2026.9.4 resuelto (`mix.exs:12`) exigen Elixir `~>1.18`.
Por evidencia de grafo, el coordinador autoriza elevar ExAgent a `~>1.18`,
alinear CI/README/alcance y exigir migración de hosts1.17. Sustituye la decisión
provisional de conservar1.17 pendiente por falta del tooling; no se eleva por
warnings ni conveniencia. Bajar ReqLLM perdería la frontera host elegida;
overrides/fork o ignorar el requisito fingirían soporte. Se verifican pares
existentes1.18.4/OTP28.0 y1.20.0/OTP29.0.5, no cada patch ni OTP27; evidencia
histórica1.17 permanece con su fecha.

**Verificación R1.1:** llamada real a API pública ReqLLM con transporte
sintético, sin callback de tool ejecutado ni follow-up automático; errores y
proyecciones observables. Consumidor mínimo de bytes TAR con resolución propia,
grafos/runtimes efectivos y gates del checkout registrados en roadmap; no supone
aceptación live, R1 completo ni G5. Fuente de contrato:
[guía host V1](https://hexdocs.pm/req_llm/1.24.0/host-integration.html).

### 8.16. Follow-up R1.1: Mint HTTP/1 framing (2026-09-21)

Hex/CNA identifican CVE-2026-82672 en Mint1.10.0 del baseline: aceptar sufijos
inválidos en chunk-size puede desincronizar respuestas con origen atacante,
intermediario estricto y conexiones reutilizadas. Afecta la garantía general de
asociar datos a la request correcta, no sólo un diagnóstico del compilador.
El coordinador autorizó corregir exclusivamente Mint a1.10.1 y elevar floor a
`~>1.10 and >=1.10.1`; se conserva HPAX y el resto del lock. Alternativas de
parchear parser privado o desactivar pools globales duplicarían responsabilidad.
Migración: hosts fijados1.10.0 actualizan lock; no cambia API ExAgent. Verificación:
fixture real loopback por StreamTransport rechaza suffixes inválidos, control
positivo de extensión válida, suite offline y consumidor nuevo. Evidencia previa
a este cambio no acepta los bytes posteriores.

### 8.17. R1.2–R1.3: adapter buffered y continuación portable (2026-09-21)

**Problema:** la frontera host probada no está conectada a Model/run y los mensajes
actuales no retienen metadata de contenido/tool ni reasoning_details. Conservar
sólo texto/tool args pierde firmas/IDs necesarios en un siguiente turno.

**Decisión:** `ExAgent.Models.ReqLLM.new/1` recibe spec de catálogo o explícita,
credencial/base URL por instancia y opciones acotadas. Una `generate_text/3` por
operación con `max_retries:0`; tools upstream llevan un callback inerte, nunca el
callable ExAgent. El loop sigue validando/autorizando/ejecutando. Opciones HTTP y
provider permitidas explícitamente, reservadas rechazadas antes de IO. Streaming
se rechaza hasta R1.4, y output nativo permanece R2.3, sin falsa paridad.

**Datos:** Text/Thinking/ToolCall añaden `metadata` JSON portable; Response añade
`continuation` opcional, versión1, con provider/model/endpoint resueltos, metadata
de mensaje y reasoning_details portables. No se guarda Response/Context upstream,
provider_meta completo, config/credenciales ni callbacks. Codec conserva esos
campos y valida versión/datos; ausencia sigue leyendo históricos. Rehidratación
usa sólo structs públicos construidos por código confiable y un vocabulario fijo
de claves, nunca módulos/átomos elegidos por datos. Continuación se liga al modelo
y destino: cambiar proveedor/modelo/gateway rechaza en vez de reenviar una firma.

Imagen de entrada usa `User.content` con mapas JSON tipados `text`, `image_url`
(URL) o `image` (base64 + media_type); requiere modalidad image declarada en spec.
Vídeo/audio/files y partes desconocidas rechazan antes de IO; salida inesperada
rechaza antes de efectos de tools. Texto, thinking/signatures, tool IDs/metadata
y datos reasoning expuestos por upstream se preservan sin parsers wire propios.

**Alternativas:** persistir estructuras ReqLLM acopla snapshots a upstream;
guardar respuesta wire demanda parsers propios; desechar metadata rompe el turno
siguiente. Campos aditivos con schema propio conservan contratos existentes y
sirven a proveedores nuevos. Snapshots actuales siguen usando codec de mensajes;
downgrade a lectores anteriores puede perder estos campos y no acepta continuación.

**Limitación temporal explícita:** stock1.24.0 destruye presencia de uso, confirmado
por review fresca R1.1. Este adapter devuelve uso desconocido, nunca cero inventado;
budgets monetarios fallan cerrados. Es estado runtime temporal, no el objetivo
revisado de R1.5 en8.22 (host exacto y métricas orientativas); no se exige ya
extensión upstream para recuperar presencia perdida. No se importa el
spike ni se parsea wire privado. Identidad se toma del modelo resuelto, no de
provider inferido por un decoder con el ID sin catálogo.

**Migración/verificación:** nueva ruta opt-in mientras R1.8 conserva wrappers
existentes; retirada tras paridad, no modo dual permanente. Regresiones verticales
Model/run con ReqLLM real/transporte sintético, efectos contados, fallo sin replay,
codec/snapshot y segundo turno inspeccionado; consumidor TAR de API ExAgent.

**Resultado y bloqueo:** Chat tools/batch/Ecto e imagen declarada, firma Anthropic
tras snapshot y reasoning cifrado Responses con `store:false` pasan offline.
Stock Google pierde thoughtSignature de functionCall antes de exponer ToolCall;
por autorización expresa se rechazan temporalmente tools Google/Vertex (también
output tool) antes de IO. Se conserva prueba de pérdida stock y guard cero IO.
R1.3 quedó parcial/bloqueada;8.22 cualifica capacidades por perfil, excluyendo paths
con pérdida. Otras modalidades Google no se certifican sin su prueba.
R1.5 runtime sigue stock/unknown hasta integrar el nuevo contrato orientativo;
spike aislado todavía no es dependencia ni API aceptada.

### 8.18. Review buffered y gate R1.4: límites seguros (2026-09-21)

**Problemas demostrados:** review fresca del TAR61eaffda encontró (A1/P1)
`arguments:"[]"` convertido a `"{}"` por stock buffered con metadata vacía,
permitiendo un efecto de tool object-compatible; (A2/P1) bloque Anthropic
redacted_thinking borrado antes de exponer mensaje/continuación; (A3/P2) profile
thinking true pese a capability false. Reproducción root confirma los tres.
El decoder+builder stock pierde información; ExAgent no puede reconstruirla con
las APIs públicas actuales. Preservar sólo lo que llegó no acepta esa frontera.

**Decisión autorizada:** todas las tools y output Ecto vía tool del adapter ReqLLM
se rechazan antes de IO; también toolcalls no solicitadas e historial con calls.
No se altera custom Model, Test ni providers legacy. Anthropic con thinking
explícito, capability reasoning no explícitamente false, o historial Response se
rechaza antes de IO; thinking visible inesperado también falla. El profile sólo
declara thinking para OpenAI con capability enabled y sin supported:false.
Es guard temporal, no fix upstream ni aceptación R1.2-tools/R1.3 completa.
El alcance final revisado está en8.22, sin levantar esos guards. Se mantiene texto/imagen y reasoning-only Responses
en las rutas probadas; datos JSON/snapshot propios siguen portables.

Alternativas descartadas: parser wire privado, inspeccionar raw provider_meta
eliminado, tratar cada `{}` como inválido o aceptar datos reparados silenciosamente.
El criterio original de exigir raw público se sustituye por el gate semántico del
sobre en8.22; bloques requeridos perdidos mantienen el perfil cerrado hasta release
oficial fiel cualificada. Fork/path/patch quedan fuera del plan aprobado.
Migración temporal: usar rutas ya aceptadas para tools o esperar la frontera fiel;
las regresiones demuestran guard ceroIO/efectos y controles válidos custom/Test.

**R1.4 bloqueada en el corte2026-09-21; criterio reabierto por8.22:** loopback real por `stream_text/events/close` demuestra apertura
ansiosa upstream (envoltura lazy posible), vista única, terminal incompleto visible
y cleanup socket/metadata ante close/halt/owner kill. Pero no hay presupuesto
público de bytes predecode: frame256KiB llega intacto y frame incompleto512KiB no
se corta en la ventana2s. Watermark es de chunks, no bytes, y los kwargs documentados
finch_name/high_watermark/metadata_timeout fallan validación provider stock. No se
integra streaming ni otro transporte/SSE/fork; `request_stream` sigue unsupported.
Medición acotada, no afirmación de memoria infinita ni auditoría de todo upstream.
Un evento finish con razón incomplete y tool_call inválida no permite efectos.

**Verificación:** reproducción roja/verde de guards, suite offline nueva,
consumidor de bytes nuevo textual+guard/custom y probe streaming acotada. R1.6
opciones/settings textuales continúa siendo trabajo independiente; R1.7/R1.8
no podían cerrar paridad bajo aquel criterio. La salida vigente es R1.2 gate del
sobre y contratos operativos/de uso/perfiles de8.22, todavía sin pases nuevos.

### 8.19. R1.6 textual: precedencia y fuente de instrucciones (2026-09-21)

**Problemas reproducidos:** el adapter aceptaba `http_options.receive_timeout`
pero siempre lo sustituía por60s cuando settings.timeout era nil. Además prefijaba
params.instructions a mensajes que ya contenían esas instrucciones: duplicaba el
primer turno y podía reinsertar contenido excluido por una proyección de hooks.

**Decisión/beneficio general:** precedencia única `ModelSettings.timeout` no nil,
después default HTTP por instancia, finalmente60000ms. La opción se envía una sola
vez como receive_timeout de ReqLLM, sin duplicado en req_http_options. Sigue siendo
inactividad de transporte, no deadline total. No se introducen campos nuevos ni
se cambia semántica de ModelSettings para los otros providers.

**Corrección de 2026-11-19.** Una instancia con 113 ms de inactividad recibía
30 s si el run tenía ese plazo y heredaba el timeout. El tiempo restante se
aplica ahora después de resolver el valor explícito, el de la instancia o el
default de 60 s. Fallback pospone la resolución hasta elegir al candidato,
incluidos los respaldos anidados. Fijar el timeout en el run como solución
manual impondría el mismo valor a todos los candidatos. Los modelos propios
siguen recibiendo el límite en el dispatch, también tras confirmar un intent.
Los checkpoints que guardan settings conservan el valor declarado. Un valor
numérico persistido por una versión anterior se trata como explícito al
restaurar. Los formatos estructurales que omiten el timeout siguen usando
la configuración de la reanudación.
Pydantic AI también distingue el timeout del cliente del plazo de una petición.
En ExAgent, el plazo del run abarca todos los intentos de Fallback.
[ModelSettings de Pydantic AI](https://pydantic.dev/docs/ai/api/pydantic-ai/settings/)

Los mensajes seleccionados por core/capabilities son la fuente de instrucciones,
como en los encoders legacy: params.instructions es metadata de definición, no
un segundo prompt que el adapter pueda insertar. Request.instructions/Part.System
explícitos del historial siguen codificándose. Alternativa fallback «si no hay
System» descartada: reinsertaría contenido que un hook retiró deliberadamente.

**Impacto/migración:** el default HTTP por instancia ahora funciona y los system
prompts no se duplican. Clientes directos de Model deben incluir instrucciones en
messages; core y Server ya lo hacen. No se restablece extra wire libre, auth por
instancia permanece protegida y guards de fidelidad intactos. Verificación: API
ReqLLM real con transporte sintético inspecciona payload/opciones, defaults,
precedencia, auth/gateway separados y cero IO para opciones inválidas; escenario
textual con hooks/compaction y checkpoint verifica que proyección no altera historia.

### 8.20. Req compatible con el transporte buffered real (2026-09-21)

R1.6 loopback real demostró que ReqLLM1.24 genera `finch: [name: ..., pool_timeout: ...]`,
pero Req0.6.1 del lock pasa esa lista como nombre a Finch0.22 y falla en
Registry.lookup antes de conectar. El adapter sintético no ejercía esa frontera;
la resolución limpia anterior a Req0.7.4 tampoco aceptaba el lock raíz.

Con autorización expresa se eleva requisito a `~>0.7.4`, actualizando sólo Req y
dependencias estrictamente exigidas por resolución. API `finch: options` llegó
en0.7.0;0.7.4 es el patch concreto validado, con fixes de params/redirect posteriores.
No se afirma que sea el primer patch que soportó la API. Req0.7.4 exige Elixir1.15,
por debajo del mínimo1.18 existente; se mantienen floors Mint/HPAX.

Beneficio: funcionar por HTTP real y proteger consumidores nuevos, sin shim
privado ni doble transporte. Alternativas descartadas: mantener lock roto conocido,
recortar la lista Finch perdiendo pool_timeout, o parchear callbacks privados.
Migración: hosts fijados a Req0.6 actualizan; adapters-función de tests siguen
funcionando pero0.7 emite deprecaciones que se registran sin ocultar. No corrige
ningún gap de args/bloques/bytes/usage ni autoriza publicar ExAgent.

Verificación: loopback buffered/timeout/redirect/retry real en raíz, suite offline,
focales y consumidor nuevo. Se conservan rojos0.6.1 y diferencia de grafos.

### 8.21. Presupuesto total por instancia, separado de receive (2026-09-21)

R1.6 demostró por HTTP trickle que `ReqLLM.generate_text/3` admite un presupuesto
total50ms independiente de receive500ms (termina≈51ms), y por callback bloqueada
que puede detener su Task propia. El adapter no exponía ese control: la necesidad
concreta de acotar una operación buffered justifica `total_timeout` por instancia,
autorizado por el coordinador. Positivo en ms o nil (hereda default upstream,
normalmente infinity), sin nuevos campos globales ModelSettings ni pool knobs.

Se traduce sólo al keyword público homónimo ReqLLM; no a receive_timeout ni a una
deadline de todo el agente. Timeout total vuelve como RequestError saneado con
reason `{:timeout, :total}`, sin body/key. Invalididad, extra/reservados y valores
de otros tipos rechazan antes de IO. No promete deshacer efectos ni cancelar
descendientes arbitrarios creados por código host.

Alternativas: renombrar receive sería falso; usar sólo configuración global pierde
aislamiento por instancia; un watchdog/transport propio duplicaría ownership.
Migración aditiva: nil conserva comportamiento previo, un entero acota esa llamada.
Verificación por Model/run con HTTP real retenido, una request, cierre del socket,
error/uso desconocido y controles negativos; no afecta guards de tools/metadata.

### 8.22. ReqLLM oficial sin fork: contratos cualificados y gate del sobre (2026-09-22)

**Decisión de diseño aprobada por el coordinador bajo el encargo del usuario.**
Esta unidad es documental: no cambia guards, código, dependencias ni aceptación.
El usuario autorizó también implementación posterior, en otra Task tras revisión.
Leer el relevo no activa ese trabajo. Evidencia y fuentes versionadas en
[dirección §9](../development/framework-direction.md#9-investigación-jido-reqllm-del-2026-09-22).

**Problema demostrado.** ReqLLM stock1.24.0 transforma argumentos JSON no-objeto
en objeto vacío, borra presencia de uso y ciertos bloques de continuación, y no
ofrece cota dura de RAM/bytes antes de decode. La revisión de Jido AI2.3.0 y main
confirma que su normalización tampoco recupera esos datos; su token de continuación
no reemplaza CAS ni no-replay. Los resultados previos691/0/28 son históricos.
No se ejecutó una prueba del sobre en esta decisión.

**Beneficio y límite.** Conservar un Model mínimo y runtime propio, delegando
transporte/codecs a una **release oficial stock de ReqLLM**, permite retirar
responsabilidad duplicada sin mantener fork, vendoring, patch, monkeypatch,
parser wire privado, SSE propio ni runtime Jido. No se adopta main ni un spike.
Un perfil que necesita información perdida permanece cerrado antes de IO.

**Tools: primera hipótesis a probar en R1.2.** Anunciar para cada tool un sobre
obligatorio genérico `{"arguments": objeto_lógico}`: objeto exterior, única
propiedad `arguments` requerida y `additionalProperties:false`; dentro se conserva
el schema lógico soportado. `{"arguments":{}}` permite una tool vacía legítima;
`[]` normalizado a `{}` carece del campo y debe fallar. No es una reparación
upstream ni una promesa de fidelidad de bytes raw/duplicados que el decoder perdió:
el contrato valida el **objeto semántico recibido**. Invalidez explícita, JSON
truncado y terminal incompleto nunca se reparan a válidos. No usar defaults para
el sobre ausente, coerción ni fallback al wire previo.

La frontera valida sobre y schema lógico localmente, expone args lógicos a hooks
y revalida los efectivos antes de permisos y efecto; identidad no muta, hooks no
amplían autoridad, callbacks ReqLLM son noop y sólo ExAgent ejecuta. El sobre no
autoriza casts/defaults nuevos ni cambia Ecto como autoridad final. Un schema mapa
con `compiled:nil` en ReqLLM.Tool no equivale a validación JSON Schema local.

**Schemas e historia.** No anidar S ciegamente: `#`, `$defs`/refs relativas, `$id`,
anchors, `$dynamicRef` y refs externas pueden cambiar de raíz/resolución. Elegir
un subconjunto representable explícito, con rechazo antes de IO, o una transformación
pequeña demostrada; no construir preventivamente un rewriter JSON Schema general.
Probar required/optional/defaults, additionalProperties, boolean schemas, anidación,
arrays/enums/nulls y strict del payload efectivo, sin convertir opcionales en
obligatorios silenciosamente. Versionar proyección wire/codec y migración de
historia/snapshots; preservar orden, IDs, metadata permitida y sobre exactamente
una vez en el segundo turno. No envolver retroactivamente llamadas inválidas para
convertirlas en válidas, ni adivinar versión de historia por su forma. La política
de migración/rechazo de datos anteriores se fija antes de levantar guards.

**Uso y límites.** Separar contadores exactos HOST de requests/intentos/tools y
admisión atómica por identidad de métricas de proveedor: tokens/cache normalizados
o reportados, coste estimado y su calidad/procedencia/disponibilidad. Cero normalizado
no es cero observado; tampoco se infiere unknown por ser cero. No reconstruir
presencia inexistente ni facturación. Conservar unidades USD/céntimos, semántica
cache/reasoning, snapshots acumulativos y no doble conteo entre evento/terminal,
restore o descendientes. Falta de contabilidad no bloquea ejecución ordinaria por
sí sola cuando hay límites host; un solicitante de límite estricto dependiente de
datos ausentes recibe rechazo explícito, nunca degradación silenciosa a best-effort.
Umbrales estimados pueden frenar admisiones futuras y excederse con operaciones
en vuelo; no son saldo reservado ni techo de factura. R1.5/R3.3 fijan nombres,
errores y migración de Usage/UsageLimits/OTel antes de integración.

**Streaming.** Una vista y una interacción, lazy en la frontera ExAgent, terminal
completo válido antes de efectos, cleanup de transporte/metadata en éxito, halt,
excepción, timeout y muerte del owner. `process_stream/2` con callbacks y Response
final es candidato preferido por evitar otro materializador provider-aware; gates
pueden elegir `events/1` si ofrece mejor frontera pública. No mezclar vistas ni
reenumerar. Stock `process_stream` hace `Enum.map`: coste O(respuesta), sin hard
RAM predecode y sin promesa similar para buffered. Esa renuncia **no** elimina
deadlines, admisión/concurrencia, queues y retención propia postdecode acotadas en
chunks/bytes, máximo de salida solicitado, medición con consumidor lento ni cleanup.
Documentar historia canónica y asignaciones previas al umbral; no anunciar
backpressure end-to-end ni opciones que stock rechaza.

**Perfiles.** Mínimo inicial obligatorio: Chat-compatible sin reasoning ni features
provider-native, con tools/Ecto-tool/stream en combinación exacta modelo/endpoint/API
y configuración cualificada. Model custom, specs fuera de catálogo y gateway por
instancia conservan extensibilidad. Responses/Anthropic/Google son capacidades por
combinación probada, no cuatro familias obligatorias para cerrar R1 por catálogo.
Excluir antes de IO los paths que pierden metadata; `reasoning.enabled:false` no
prueba ausencia de bloques requeridos. No fallback silencioso de proveedor/modelo.
G2 live sigue requerido para lo anunciado, igual que G3–G6 para sus perfiles.
ReqLLM commit `3536ff94ce050cea15aaf285ad2c6bfeac6809bc` sobre Anthropic es pista
para futura release oficial, **no** fix publicado/adoptado ni aceptación Google.

**C7 intacto.** Persistir llamada lógica exacta, args efectivos, versión de
definición/codec y outcomes; claim atómico, autoridad vigente al restaurar y
no replay de pasos confirmados. Crash entre efecto y save conserva incertidumbre;
ni lease expirado ni token firmado autorizan repetir. R4/R5 no se rebajan.

**Alternativas.** Esperar releases oficiales es válido para capacidades excluidas;
exigir raw/presencia/cota dura de toda operación bloquearía el producto y ya no es
el contrato aprobado. Prohibir todas las tools que acepten `{}` pierde tools vacías
y defaults legítimos; no es la vía elegida. Copiar reparación Jido, retirar guards
sin gate, mantener fork o dos transportes generales contradice la decisión.

**Impacto y migración.** Major conjunta: envelope wire y codec/history versionados,
semántica/calidad de Usage y presupuestos explícitos, límites operativos del stream,
capacidades cualificadas y retirada del transporte/helpers duplicados en R1.8.
Los consumidores revisarán snapshots, tools/schema strict, exportación OTel,
unidades y requisitos de límites estrictos. No conservar legacy general permanente;
un puente necesita consumidor real y criterio de retirada. Los guards actuales y
el unknown/fail-closed temporal describen sólo implementación presente, no el objetivo.

**Verificación/salida.** Gate stock real + transporte sintético de R1.2 antes de
levantar guards: negativos no-objeto/truncados/sobre inválido, controles positivos
vacío/no vacío, cero/una ejecución, IDs, schema/strict, history/codec/output y
autoridad. Buffered y una vista stream; después R1.3–R1.8 y R2–R9 con A1–A10/G1–G6.
Los criterios afectados se reabren, no pasan por cambiar prosa; ver
[aceptación](../development/production-acceptance.md) y el prompt checkout-only
`docs/prompts/continue-v2-reqllm.md`. Si el gate exige fork/API privada/rewriter
general o permite un efecto inválido, parar esa opción y conservar el guard.

### 8.23. R1.2 buffered: sobre lógico versionado, subset inicial (2026-09-22)

**Unidad en implementación; revisión fresca y aceptación final pendientes.** El
gate inicial stock `generate_text`/`process_stream` discrimina argumentos inválidos
de vacío/no vacío válido con cero/una ejecución. El sobre evita que `[]`→`{}`
autorice una tool vacía; no reconstruye bytes ni claves duplicadas perdidas.

La capacidad de instancia `tool_profile: :chat_tools_v1` exige OpenAI con metadata
explícita `extra.wire.protocol: "openai_chat"`, tools enabled y reasoning disabled;
no infiere API por nombre. Strict tools true y provider options adicionales se
rechazan. Es cualificación del protocolo/configuración, no un backend legacy nuevo.
Sin perfil, el guard sigue rechazando tools. ReqLLM recibe callbacks noop,
`strict:false`, `json_repair:false` y `max_retries:0` protegidos. Stock omite el
campo wire `strict` cuando es false: se prueba esa ausencia y el schema íntegro,
modo no-strict de Chat; no se atribuye un campo false que no envía. No hay G2 live.

El helper `lib/exagent/models/req_llm_envelope.ex` transforma schemas raíz `type:object` o
booleanos, sin refs/identificadores/dialecto explícito: rechaza `$ref`, `$defs`,
`$id`, anchors/dynamic y cualquier keyword fuera del subset antes de IO. Recursión
sólo por posiciones schema conocidas, no por defaults/enum/const. Permite
properties/patternProperties/dependentSchemas, additionalProperties/items/contains/
propertyNames/not/if/then/else, anyOf/allOf/oneOf/prefixItems y constraints escalares
de tipos/rangos/longitud/items/propiedades, enum/const/required/format; anotaciones
title/description/default/examples/deprecated/readOnly/writeOnly son inertes.
JSV/Tool valida schema y datos, sin insertar defaults ni coerciones. El dominio
lógico ya exige objeto: raíz true se anuncia como type:object y false sigue false.
Ecto genera embeds inline; no necesita un rewriter de refs. Strict no se habilita
convirtiendo optional en required.

La respuesta canónica contiene args lógicos mapas y metadata
`arguments_codec: "exagent.arguments/1"`. Continuation v2 añade el mismo codec,
con target provider/model/endpoint. Proyección valida schema actual y ambos markers
antes de envolver exactamente una vez. Historia de tools sin versión, args string,
schema incompatible o markers alterados rechaza; el codec JSON sigue leyendo v1
textual, pero no migra llamadas antiguas por inferencia. Snapshots/compaction usan
el codec de mensajes y preservan los markers. Hooks ven args lógicos validados y
se revalidan efectivos antes de permisos; este perfil liga ID, nombre y metadata
de llamada, manteniendo sustitución legacy/custom previa fuera de este contrato.

En ReqLLM, un resultado que codifica como string JSON se proyecta como texto.
Así un `Date` o un `Decimal` llega igual al modelo antes y después de cargar
el historial. La normalización ocurre al construir el mensaje de transporte
para preservar el tipo del resultado en el historial vivo del host.

Alternativas descartadas: envolver toda historia antigua legitimaría argumentos
inválidos; mover schemas con refs cambiaría raíz; un rewriter general/fork excede
la frontera. Impacto major: adoptar el perfil explícito y reiniciar o migrar fuera
de banda conversaciones con tools antiguas, conservando outcomes para no replay.
No se añade C7, stream ExAgent ni nueva contabilidad en esta unidad; uso sigue
unknown. Verificación integrada, oráculos y límites se registran en roadmap.

**Corrección de ownership autorizada tras rojo nuevo.** El gate TCP con tool JSON
completo dentro de HTTP incompleto rechazó timeout sin efectos, pero owner kill
con total_timeout finito dejó socket abierto más de1500ms. Stock TimeoutBudget
usa async_nolink con el temporizador en el caller: la muerte de éste pierde el
cancel. No se modificó upstream. El boundary buffered común del adapter ahora
usa un guardian host con monitor del caller, worker enlazado y handshake previo
a IO; deadline constante y cleanup al recibir resultado, excepción, timeout o
DOWN del caller. No accede a supervisor/PIDs privados ReqLLM. Se propaga el
contexto OTel mediante los helpers existentes y se conserva una sola interacción.
`total_timeout:nil` hereda explícitamente `Application.get_env(:req_llm,
:total_timeout,:infinity)` sin cambiar config global; un valor de instancia manda.
El backend recibe `total_timeout: :infinity` interno, y la duración la impone el
host. Es un cambio de lifecycle también para texto ReqLLM, sin afectar Model
custom/Test/legacy. No cubre procesos descendientes arbitrarios que un callback
externo cree; no añade streaming ni garantía de RAM predecode.

**P2 de revisión fresca, reproducido y corregido:** un guardian suspendido podía
aceptar un resultado terminado después del deadline porque los mensajes pendientes
ganan a `receive after 0`. El worker ahora marca tiempo monotónico al terminar
Backend/contexto y el guardian exige `completed_at < deadline`, incluso si su timer
no pudo ejecutarse a tiempo. Resultado tardío implica timeout y cero efectos;
resultado terminado a tiempo puede entregarse después si el guardian estaba
suspendido. El contrato limita finalización de la interacción, no garantiza
scheduling realtime ni una hora absoluta de entrega. La regresión fuerza ambos
órdenes y conserva reap, IDs y conteos; el presupuesto del run sigue separado.

### 8.24. R1.4: stream cualificado, ownership y retención postdecode (2026-09-22)

**Problema y beneficio.** El sobre buffered aceptado parcialmente en revisión fresca
`task_16e800274a86` permite reutilizar la misma validación al completar un stream.
ReqLLM stock1.24 ofrece `process_stream/2`, callbacks y Response final: evita un
materializador provider-aware propio y mantiene una sola vista. La integración usa
`stream_text/3` y `StreamResponse.close/1` públicos, sin parsers/transportes propios,
fork ni manipular handles privados. El guard sólo se abre para `chat_tools_v1`
(diseño8.23), con la misma historia/Envelope/traducción buffered y callbacks tool noop.

**Ownership.** Ninguna request antes de enumerar. Un guardian host monitoriza al
enumerador; productor enlazado espera handshake antes de crear y consumir backend.
Registra el StreamResponse público con ACK antes de callbacks. Si muere el caller
antes de ese registro, terminar el productor usa el lifecycle enlazado ordinario
de upstream: el gate mata owner durante un callback público de telemetry previo
al retorno de stream_text y observa cierre TCP. Durante registro se prueba metadata
DOWN, productor/guardian DOWN y socket cerrado. Después, el guardian conserva la
capacidad pública de close. No depende de un `after` ejecutado por un proceso muerto.
Usa shutdown con gracia finita100ms, luego kill y reap si el productor atrapa exits,
y close idempotente; se propaga
el contexto OTel con helpers actuales. No posee descendientes arbitrarios de callbacks.

Cada delta exige la siguiente demanda para liberar el productor. Sólo Response
completa, traducida y validada autoriza loop/tools; deltas son provisionales.
Errores de args, length/filter/incomplete/unknown/EOF/timeout/cancel no autorizan
efectos aunque el JSON tool esté completo. No se presenta un terminal exitoso por
agotar el enumerable. Halt abandona consumo; no puede entregar un evento al caller
que ya no enumera. Resultado completo se sella monotónicamente antes de entrega,
exigiendo `completed_at < deadline`, como el guardian buffered revisado.

**Perfil operativo predeclarado.** Máximo4096 chunks públicos;65.536 bytes por
chunk y1.048.576 sumados, medidos con external_size **postdecode**, no heap/RAM.
El callback aborta antes de admitir/reenviar el chunk que excede el umbral, pero
éste y frames previos pueden estar ya asignados upstream. process_stream retiene
O(respuesta); las colas y acumulador ReqLLM pueden adelantarse al callback. No se
anuncia backpressure end-to-end ni cota upstream de bytes. Por interacción propia:
una delta sin ACK (hasta el umbral de chunk) y, al vencer el plazo, un terminal de
error; materialización admitida acotada por bytes/chunks más overhead de listas,
traducción/validación y copias temporales. La Response canónica y los snapshots
contienen historia previa: el límite no borra ni acota retrospectivamente input,
historia, resultados de tools o datos que el consumidor decida conservar.

Max_tokens solicitado: fallback4096 sólo si nil; explícito fuera de1..4096 rechaza
preIO, sin clamp. Total_timeout stream nil=60.000ms; explícito1..300.000ms, límite de
este perfil, no de todo el framework. Incluye espera por consumidor lento. Buffered
mantiene nil heredado del default público (normalmente infinity); paridad se compara
con configuración efectiva igual. Receive sigue precedencia existente. HTTP adapter
inyectado se rechaza en stream porque esa opción buffered no representa su transporte.
Admisión/concurrencia agregada usa ExecutionScope existente: la app fija
max_concurrent_requests/request_limit/deadline del scope; no hay techo global nuevo
ni contabilidad de tokens/coste nueva. Una enumeración directa Model es una operación;
múltiples enumeraciones independientes requieren admisión externa si se desea límite
global. R1.5 continúa unknown, requests host exactas y retries upstream0.

**Corrección compartida demostrada.** Con guardian de RunStream suspendido, una
respuesta Test de100 palabras encolaba203 snapshots crecientes: el ACK de deltas
no acotaba esa otra cola. Ahora cada progreso exige ACK con identidad propia; el
guardian reemplaza un snapshot actual, no acumula un backlog. El worker también
queda enlazado además de monitorizado: muerte anormal del guardian no deja un worker
esperando ACK. Monitor/trap_exit conserva parciales ante fallo del worker. Cancel
no interpreta un ACK obsoleto como permiso para avanzar. notify_progress propaga la
misma cancelación reservada que emit; tras cancel no encola otro snapshot que espere
ACK del guardian ya cerrando. Esto conserva el unwind/finalizador de Model custom;
el reap forzado existente sigue acotando código que no coopera. Es una frontera común necesaria, cubierta
con Test y ReqLLM, sin otro modo legacy. Cambia timing/backpressure de progreso;
contenido, orden y terminal público siguen el contrato existente.

Al cerrar la enumeración, el consumidor espera el cierre cooperativo si el
guardián local sigue vivo. Si ya observó su caída, pasa directamente a la
limpieza. En ambos casos envía `:kill` al trabajador al final. Un guardián
sano ya ha esperado su terminación. Si cae durante el cierre, esta última
señal alcanza incluso a un trabajador que haya activado `trap_exit` y siga
esperando demanda. Se conserva el monitor existente y la aplicación recibe
la misma causa de fallo.

**Alternativas/migración/verificación.** events seguido de to_response consumiría
dos vistas; reconstruir llamadas desde eventos copiaría materialización que stock
ya provee. Callbacks sin ACK o sólo contar chunks no acotan bytes ni snapshots.
No se eligen esas alternativas. Activar perfil explícito, revisar límites y distinguir
defaults buffered/stream; consumidores sólo confirman el terminal, no deltas. No se
migran datos adicionales: codec2/envelope1 sigue igual. Tests usan JSON/SSE loopback
real, fragmentos de argumentos, positivos/negativos, herramientas/Ecto, registro,
deadlines en cola, owner/guardian death, consumidor lento y concurrencias1/8. Umbral
de observación finita productor4MiB y cleanup2s, fixture≤2MiB; no prueba OOM ni SLO.
Registro de comandos/medidas y revisión fresca pendiente en roadmap; G2 live,
R1.5, C7 y aceptación R1 completa permanecen pendientes.

### 8.25. R1.5: contabilidad cualificada y admisión retrospectiva (2026-09-25)

**Aceptada offline en dictamen fresco final R1.5 (173/173, TAR3c7867ad).** La API pública stock normaliza
ausencia/parcial/cero indistinguibles; descartar todo uso pierde métricas útiles,
pero tratarlo como reporte íntegro inventa presencia. Usage añade `accounting`
separado de details: mapa JSON allowlisted versión1 con source, quality,
availability por dimensión, provider_presence unknown, semánticas input/reasoning
y cost estimado en cents con subtotal/availability. Valores cero son válidos.
Helpers comunes en Usage, sin jerarquía ni segundo motor. No sumar versiones,
precios o flags. Model vivo sin marker es reported al host por contrato, no prueba
wire; datos persistidos sin marker son legacy_snapshot/unknown conservando valores.

Schema implementado con claves string: version1; source=model/req_llm/aggregate/
legacy_snapshot; quality=reported/normalized/mixed/unknown; provider_presence=unknown;
input_semantics=inclusive/exclusive_cache/unknown; reasoning_semantics=
included_in_output/separate/unknown; availability tiene input/output/cache_read/
cache_write/reasoning con available/unavailable/partial. cost exige cents y
subtotal_cents numérico no negativo o nil, source=req_llm/estimator/aggregate/mixed/
unknown, quality=estimated y availability. Rechaza claves desconocidas, versión
futura, available sin valor y tipos inválidos; no atomiza bytes ni vuelca metadata.
Los helpers internos quedan en Usage (`@doc false`), sin nuevo módulo público,
replace engine ni capa de wrappers. Message.new_response y el core califican
reportes vivos; la respuesta canónica incluye la estimación ya calculada del ledger,
sin invocar el callback de nuevo al serializar ni al observar.

**P2 fresco y corrección causal:** sumar todo número de details sumaba version y
price; además atom/string y cache_read_input_tokens se mantenían como dimensiones
duplicadas. La agregación de varias contribuciones conserva sólo total_tokens,
cached_tokens, cache_creation_input_tokens y reasoning_tokens no negativos enteros.
Canoniza aliases existentes (cache_read_input_tokens/cached_input,
cache_creation_tokens/cache_creation y reasoning) una vez por contribución; clave
string prevalece sobre atom y alias canónico sobre alternativos. Metadata arbitraria
se conserva por operación/historia pero se omite al agregar, incluso si coincide:
es asociativo, y un conflicto no reaparece tras tercer fold o restore. No registry
público ni maquinaria de conflictos. Migrar consumidores que sumaban detalles
arbitrarios a su propia agregación explícita. Regresiones incluyen las6 del reviewer.

UsageLimits.accounting es strict por defecto y estimated opt-in. Strict exige
reporte suficiente para el umbral retrospectivo, nunca factura ni techo externo;
stock normalized rechaza preIO cuando hay límites métricos. Custom nil/parcial
rechaza antes de efectos posteriores para las dimensiones exigidas. Estimated
requiere request_limit finito efectivo (incluidos ancestros), admite subtotales
con datos/precio ausentes y revisa en siguiente admisión; en vuelo puede exceder.
La política de un hijo nunca rebaja al padre. Ordinary host-only sigue operativo.
ModelProfile.accounting_quality (:unknown por defecto, :reported o :normalized)
declara el contrato conocido para preflight genérico; core no ramifica por proveedor.
Un límite estimated requiere bound en el scope métrico o sus ancestros, nunca se
certifica un presupuesto agregado ilimitado por sumar bounds locales de hijos.
La validación strict considera sólo dimensiones solicitadas: input reportado con
output ausente puede satisfacer input_tokens_limit, manteniendo usage_status partial.

request_count son intentos Model admitidos y tool_calls reservas/admisiones de
batch, no HTTP exacto custom, despachos, éxitos o efectos. Identidad y admisión
ancestral siguen atómicas; no nuevo ACK/despacho ni ledger durable C7. Finalized
es independiente de cobertura: terminal nil sella, acumulativo reemplaza,
duplicado idéntico es idempotente y contradicción rechaza sin recalcular precio.

estimate_cost conserva aridades/precedencia: unknown/error explícito no cae a
upstream. Sin callback, total público ReqLLM válido es estimación USD convertida
una sola vez a cents; total_cost precede cost.total, sin sumar aliases/breakdowns.
Desde ReqLLM 1.31, el total público usa el cargo comunicado por el proveedor
cuando está disponible, incluido cero. ExAgent mantiene la calidad estimada.
Ausencia no es factura0, no tabla propia ni preflight con uso cero inventado.
cost_status known significa estimate disponible, acompañado de quality estimated;
cost_cents nil con cobertura incompleta, subtotal preservado en accounting.cost.
Cobertura de coste es independiente de tokens: un total público válido puede
estar disponible sin contadores. Terminal nil conserva precio previo como subtotal
parcial, sin reestimarlo; duplicados conservan también el resultado de validación.
Specs con pricing por componentes deben declarar USD: moneda ausente/desconocida
o distinta no se convierte a cents. La API pública sin override de pricing usa su
contrato USD documentado; no se interpreta cost legacy como tabla propia.

Snapshot Server v3 evita borrado silencioso por lectores antiguos; lectores v1/v2
califican legacy unknown. Continuation2/envelope1 permanecen: su contrato no cambia.
Session snapshot2 no almacena Usage/history, sólo coordinación/policy: no necesita
bump. Restore no recalcula
historia ni crea operaciones nuevas. Output/eventos/Server/OTel preservan calidad;
una generación por operación, subtotales separados y etiquetas allowlisted.

Alternativas descartadas: parser wire/fork, cero=>unknown, presencia inferida,
accounting dentro de details (merge numérico destruiría version), otro runtime o
pricing engine. Migración major conjunta: revisar accounting, optar por estimated
con request_limit para stock y actualizar lectores snapshot; sin bump aquí.
Gates exigidos: transporte stock sintético buffered/TCP stream, sparse/zero/custom,
ancestros/retries/ledger, codec viejo/nuevo/corrupto, restore y OTel privado;
focales/suite offline y smoke TAR fijo, revisión fresca posterior independiente.

### 8.26. R1.8: backend único y resolución (2026-09-25)

**Decisión propuesta antes de retirar y aceptada por coordinador; implementada,
perfil mínimo aceptado en revisión fresca sobre TAR6a2eb6aa, recibida2026-09-26.** El inventario
concreto vive en `docs/archive/2026-09-25-r1-retirement.md`. Los cuatro wrappers
anteriores y cinco módulos wire permiten eludir los guards cualificados ReqLLM y
duplican ownership, parsers y contabilidad. Su coexistencia permanente contradice
8.22; retirarlos permite una sola frontera de integración mantenida y extensiones
Model públicas independientes.

`Model.resolve/1` conserva structs custom y `test`/`test:label`. Strings de catálogo,
mapas explícitos y tuplas stock pasan por `ReqLLM.model/1`; un `%LLMDB.Model{}` es
spec, no implementador Model. `resolve/2` recibe opciones de instancia del
único constructor `Models.ReqLLM.new/1` para credenciales, endpoint y perfil. No
selección automática de tools por nombre/prefijo: `tool_profile: :chat_tools_v1`
sigue explícito y la misma validación actual exige metadata/capacidades efectivas.
Un string válido no certifica tools/stream, ni habilita un proveedor no cualificado.

Credenciales explícitas por instancia; no nueva lectura automática de entorno.
La app puede usar `System.fetch_env!` al construir. `:api_key` conserva precedencia
aislada; `:auth_token` sólo para Anthropic se traduce mediante opciones
públicas stock `auth_mode: :oauth, access_token: token`, sin archivos OAuth ni
refresh implícitos. Token explícito prevalece sobre api_key como en el wrapper
previo; el gate TCP comprueba headers reales, ausencia de API key con Bearer,
ausencia de subscription, precedencia y secretos omitidos en error/Inspect/history.
No claves de entorno implícitas, archivos OAuth ni refresh.

OpenAI y Anthropic usan specs stock exactos. OpenRouter catálogo conserva provider
OpenRouter y sus guards; el gateway Chat requiere una spec OpenAI explícita con
ID exacto, base_url y metadata Chat elegidos por consumidor (sin reescritura oculta).
OpenCode Go/Zen no tiene alias stock actual: rechazo explícito con migración
a spec/endpoint/auth documentados; plan Go y Zen nunca se intercambian. ZAI sí
resuelve stock `:zai`, incluso fuera del catálogo, y ya no es alias Anthropic:
la ruptura se documenta con ruta explícita al endpoint Anthropic anterior. No se
bloquea un proveedor stock válido sólo por prefijo. Anthropic
texto inicial sin reasoning puede cualificarse; tools/stream/continuación que
pierden información permanecen cerrados. Native JSON sigue R2.3.

Alternativas descartadas: aliases permanentes sin consumidor externo demostrado,
fallback legacy, inventar metadata Chat a partir de un slug y exponer headers
arbitrarios que sobreescriban auth. Los callers propios se migran al constructor
único, sin wrappers provisionales. Es ruptura major2 conjunta, nominal1.3.0 intacta;
codec2/envelope1/continuation2/snapshot3/accounting1 y lectores legacy unknown no
cambian. Las llamadas antiguas inválidas no se legitiman al migrar transporte.

**Hallazgo P2 de review R1.8 y límite explícito.** La prosa inicial de migración
prometía no saltar ninguna entrada tool wire inválida. Stock1.24 elimina siblings
id-only, null o function-name sin args/ID; Response.tool_calls/error/provider_meta/
message.metadata/call_metadata públicos son iguales al control válido sin sibling.
Reproducción TCP conserva un efecto de la única llamada válida autorizada. No hay
señal pública para rechazar todo ese batch sin bloquear también el control válido;
no se añade parser/fork. Según8.22 se validan todas las llamadas **semánticas
expuestas**, no entradas borradas upstream. No se anuncia conservación de aquella
garantía raw ni contadores host de intentos wire perdidos. Calls visibles con JSON
truncado/sobre ausente/schema inválido siguen invalidando el batch completo con
cero efectos; control con permiso deny produce cero aun si el sibling desaparece.
No se rebajan guards/autoridad ni se ejecuta la entrada inválida perdida. Matriz
durable `req_llm_loss_boundary_test` y registro fechado conservan rojo y controles.

Salida: cero referencias runtime a retirados, resolución/custom/specs/auth probados,
oráculos preservados por API ReqLLM/ExAgent, suite offline y TAR smoke del grafo
afectado; review fresca independiente recibida sin P1/P2 concretos pendientes.
El cierre documental26Sep conserva funciones/guards; no es otra revisión de runtime.
No cierre G2/R1/C7 por este ADR.

### 8.27. R2 base: identidad, selección y capacidades explícitas (2026-09-26)

**Problema demostrado antes del cambio.** Tres regresiones públicas nuevas
(`r2_base_contract_test`, seed37556, 0/3) muestran que un hook custom/Test cambia
el nombre y ejecuta otra tool, que una tool retirada de los parámetros de request
sigue ejecutándose desde el inventario del agente, y que un Model sin `profile/1`
anuncia tools y JSON como soportados. El primer intento de fixture tenía aridad
incorrecta (takes_ctx por defecto true); la reproducción corregida conserva los
efectos y outcomes reales en `/tmp/opencode/exagent-r11/r2-base-red.log`.

**Decisión y beneficio.** La identidad de una call admitida (ID, nombre, kind y
metadata) es inmutable para before_tool_execute en cualquier Model. Sólo args
pueden transformarse y se revalidan antes de autoridad/efecto. La selección de
function_tools de cada request es la lista efectiva ejecutable, preparada antes
de IO; un inventario más amplio no autoriza tools omitidas. La selección y los
callables son configuración confiable de la app, nunca del LLM. ModelProfile
declara soporte extra sólo mediante true explícito; defaults tools/JSON false
significan no negociado, no una prueba de imposibilidad del backend. Texto básico
sin profile sigue operativo; streaming continúa exigiendo su callback público.

`after_tool_execute` puede transformar el contenido de un retorno. La identidad,
el estado, el uso y la marca de omisión provienen del retorno del runtime.
Aplicar solo el contenido validado conserva un resultado válido aunque la copia
que devuelve el hook lleve metadatos incompatibles con el historial.

Antes de aceptar una respuesta del modelo, los IDs de tool call deben ser
distintos y contener entre 1 y 512 bytes de UTF-8. El límite del registro durable
se aplica también al historial ordinario para que ambos rechacen el mismo ID
antes de producir efectos.

La reconciliación valida los IDs de la respuesta efectiva antes del paso a JSON.
Así conserva la identidad de la evidencia e impide que ids como un átomo se
acepten por conversión a texto. La restauración aplica la misma regla a la
respuesta pendiente de ejecución. En un run individual el rechazo ocurre antes
del claim, por lo que un registro antiguo defectuoso conserva su revisión.

Para una continuación persistida, quien ejecuta el run codifica la respuesta
efectiva en JSON antes de enviarla al escritor. Así, una excepción de
codificación devuelve `:invalid_checkpoint_response`, conserva el historial
previo y deja pendiente el intento del modelo antes de admitir sus herramientas.
Un rescate dentro del escritor mezclaría errores de codificación con fallos del
checkpoint. Los adaptadores y hooks deben devolver partes y metadatos portables.

**Alternativas e impacto.** Conservar la excepción custom fragmenta la autoridad
y rompe correlación call/result. Filtrar únicamente schemas enviados no limita
efectos. Defaults permisivos equivalen a certificar una extensión desconocida.
No añadimos registry, jerarquía de capacidades, segundo plugin system ni un modo
legacy. Ruptura conjunta v2: hooks que redirigían nombres deben seleccionar tools
antes de request o usar un callable dispatcher explícito con identidad propia;
custom Models que sí implementan tools declaran supports_tools:true y demuestran
su contrato. JSON no se declara por pasar Ecto-tool. Fixtures existentes de batch
conservarán efectos/errores/orden usando nombres originales efectivos y hooks de
args, con pruebas negativas separadas de sustitución. No cambia versión nominal.

**Verificación/salida.** Regresiones públicas sync/stream de identidad y selección,
negativo preIO y texto positivo de Model sin profile; gates core/tool/schema/event,
suite offline y consumidor externo Model/tool del TAR fijo. R2.3 nativo permanece
separado. Codec/envelope/continuation/accounting y guards aceptados no cambian.

**Dos huecos adicionales reproducidos en R2.5.** El before-tool recibía contexto
con tool_name/tool_call_id nil, aunque el callable posterior los tenía; ahora ambos
reciben identidad/retry de la misma call inmutable. Una excepción before-tool se
clasificaba unknown como si hubiera IO; el boundary de ese hook ahora produce
not_executed y tool_hook_failed, sin retry automático. Excepciones del callable
y timeouts en vuelo conservan unknown; el after-hook sigue preservando el efecto
confirmado. Rojo focal4/6 seed37556 en `r2-hooks-red.log`; no promesa de rollback.
Además, callable nil/aridad incompatible alcanzaba el modelo: rojo6/7 en
`r2-callable-red.log`. La selección ejecutable ahora exige función de aridad2 con
takes_ctx:true o aridad1 con false, antes de IO; error invalid_tool_callable con
nombre. Tool.prepare continúa sirviendo para schemas/proyección sin callable
(incluida output tool interna); sólo la admisión ejecutable exige esa función.
Migración: corregir takes_ctx/call de definiciones inválidas, no añadir callbacks
ficticios para schemas que no deben ser herramientas ejecutables.

### 8.28. R2.1: superficie pública y pausa coherente (2026-09-26)

**Mapa de estabilidad para la major, todavía no publicada.** Estable significa
contrato que v2 pretende mantener con SemVer, no aceptación externa universal.
C7 aún no implementado es alcance pendiente, no experimental para eludir aceptación.

| Superficie | Clasificación y frontera |
|---|---|
| ExAgent.new/run/run_stream/run_child | Pública estable: definición reutilizable, ejecución/DI/settings por run; run_child fija ancestros. No serializar definición/callables. |
| Result map, RunError, CheckpointError | Públicos estables: output completo al éxito; error conserva progreso/uso/modelo confirmado. Retry-save no es retry-run ni borra efectos. |
| Message.Request/Response, Part.*, codec, Usage | Públicos estables en subset cualificado: IDs, orden, args lógicos, outcomes/calidad; continuación JSON versionada, no structs ReqLLM persistidos. |
| Model/Profile/RequestParameters/Settings | Extensión pública estable: Response y siguiente modelo por interacción, stream opcional lazy con terminal único. Soporte extra explícito. Átomos native/prompted/auto no prometen implementación. |
| Tool.new, Tools/deftool, validación/definition, RunContext | Públicos estables: schema lógico, DI/contexto; prepared_validator y execution_scope opacos. |
| Capability | Hooks públicos estables ordenados, módulo o struct. Selección pre-request: model, settings, params.function_tools, request_messages; deps confiable de app. Identidad/scope/ledger/prepared_tools internos, no sustituibles. |
| Server, Session, snapshots, Store, PubSub, Event, policies | Públicos existentes con ampliaciones R3–R5 pendientes; Store actual single-writer snapshots no claims/CAS, PubSub avisos no cola durable. |
| RunEvent/on_event, on_progress | Bridge interno/avanzado de runtime con datos vivos, no envelope portable; Event/Server para integración serializable. Uso previo sigue funcionando, no nuevo bus. |
| ExAgent.Run, Capabilities, operaciones ExecutionScope, SnapshotData, ErrorProjection, helpers ReqLLMEnvelope/Buffered/Stream | Internos aunque accesibles: no compatibilidad de campos/funciones privadas; usar dispatchers/codecs públicos. |
| Perfiles/integraciones no cualificados | No soportados/no verificados; experimentales sólo si expresamente identificados. Catálogo/callback ausente no convierte desconocido en sí. |

**Hooks y datos.** before_model selecciona por request; request_messages proyecta
sin alterar historia y se limpia al aceptar respuesta. after_model puede transformar
la respuesta/batch antes de admisión de tools: identidad única, tamaño, schema y
autoridad se aplican al batch efectivo. before_tool recibe una call ya admitida y
sólo modifica args, sin sustituir identidad. Hooks son Elixir confiable, no sandbox
contra código host malicioso que haga IO propio. Fallo pre-request conserva cero
intentos; post-request conserva respuesta/uso/modelo confirmados; cada call tiene
outcome y no hay retry automático de IO incierto.

**R2.2 sin cambio de formato.** Reutiliza diseño8.23–26: envelope1 sólo wire,
args canónicos con marker, continuation2 ligada al target, accounting1 y Server
snapshot3. Lectores v1/v2 conservan uso legacy unknown; calls ReqLLM sin marker
rechazan, no se envuelven para legitimarlas. Migración fuera de banda sólo de
datos cuya validez/target pruebe la app, preservando IDs/outcomes/no-replay; nueva
conversación es opción explícita. Proyección/compaction/restore conservan estos
datos. No mensaje opaco ni bump preventivo para R2.3 sin requisito nativo real.

**Pausa futura: diseñada, no implementada.** La aprobación callback actual bloquea
memoria y Session.pause sólo frena turnos: ninguna es un run durable suspendido.
Mantenerlas como C7 fingiría recuperación. Se extenderá el mismo result map con
status paused, output:nil, progreso y referencia versionada a continuación.
Sync devolverá `{:ok, result}` y stream `{:result, result}` con status paused,
significando suspensión confirmada, no éxito final. Server conservará el resultado
y publicará run_paused, no run_finished. No se implementan estas ramas ahora.
Sólo después de ACK Store confirmado; sin Store capaz, rechazo pre-efecto.
El stream termina y resume abre otra enumeración correlacionada.

run_id identifica la ejecución lógica y permanece al continuar; attempt_id
distinguirá ownership/reanudación (campo nuevo a concretar en R4), model_request_id
cada intento Model, tool_call_id cada call. request_id de Server identifica la
solicitud del caller, no la aprobación. Continuation/approval tendrán IDs propios,
revisión CAS y versión de definición/codec; decisión repetida idéntica idempotente,
opuesta/revisión obsoleta conflictiva. Rehidratar definiciones/deps confiables,
nunca scope/funciones/modelo con credenciales serializados.

Persistir un frame con respuesta lógica, orden del batch, args efectivos validados,
definición/policy/decisión y outcome por call; no repetir pasos confirmados. La call
pendiente no es ToolReturn exitoso ni unknown de IO: su estado pendiente vive en
continuación separado de historia cerrada. Tras crash, IO sin confirmación queda
incierto y necesita reconciliación/retry explícito, nunca replay por lease expirado.
Antes de paused, recolectar/finalizar trabajo propio hasta frontera acotada sin
workers huérfanos. R4 decide schema/atomicidad/fencing; R5 prueba reinicio y dos
resumers con autoridad vigente y contadores restaurados sin doble suma.

**Compatibilidad, alternativas y verificación.** No PausedResult paralelo, excepción
de control normal ni callback bloqueante vendido como persistencia: un estado del
resultado común evita divergencias. Consumidores futuros deberán discriminar status
en vez de asumir ok=output final y aceptar run_paused; hoy no reciben ese estado.
No firmas nuevas resume/approve antes del Store atómico. ADR no acepta C7: faltan
A6/A7, R4/R5 y R2.3 para cerrar R2. Reusar pruebas actuales de error/progreso/stream
y snapshots, no una pausa simulada para declararla implementada.

**Extensiones R2.6.** Model posee una interacción, Tool callable/schema, Capability
selección/transformación confiable, Store IO confirmado/codec portable, PubSub
broadcast/subscribe con error explícito, policy transición de Session. Callback
opcional ausente significa no soportado o noop documentado; snapshot jamás implica
CAS. Mantener behaviours sin jerarquía adicional; R4 negociará atomicidad cuando
exista esa operación. La app selecciona módulos/config confiables; bytes guardados
no eligen implementadores arbitrarios. Consumidor externo prueba Model/tool con
positivo y negativo preIO, grafo fijo y sin APIs privadas; no cambiar Store/PubSub/
policy para llenar una unidad ya satisfecha por sus contratos existentes.

### 8.29. R2.3: output nativo explícito y autoridad Ecto (2026-09-26)

**Problema demostrado y beneficio.** `output: ModuloEcto` siempre crea una tool;
`ModelRequestParameters.output_object` estaba sin uso y ReqLLM rechaza native.
El gate público stock1.24 (`req_llm_native_gate_test`) demuestra formato nativo
con `generate_text`/`stream_text`, schema efectivo sin alterar required/defaults,
sin tools sintéticas ni reparación. Amplía extracción tipada sin confundir soporte
de tools con JSON Schema. Stock stream expone objetos JSON como contenido público
`:object`, mientras buffered conserva texto; no se promete identidad de bytes.

**Decisión previa a estabilizar.** Añadir `ExAgent.new(output: ModuloEcto,
output_mode: :native)`, conservando default `:tool`. Params lleva `output_object`
separado y ninguna final_result tool. JSON se decodifica estrictamente como objeto,
se valida el schema anunciado y después el changeset real (autoridad final,
incluidas reglas no reflejadas). Fallos de validación usan el retry correctivo host
existente, con nueva request contabilizada e historia de texto/Retry; nunca reparar
la respuesta inválida ni repetir automáticamente efectos. El terminal válido sigue
siendo condición previa; deltas son provisionales.

ReqLLM requiere `output_profile: :chat_json_schema_v1` explícito además del perfil
Chat-tools ya cualificado: mismo destino/protocolo, no reasoning, no strict. Usa
únicamente `provider_options.response_format` público con `strict:false` y schema
reference-free compartido con el sobre. Se conserva optional, null y defaults
inertes exactamente; refs/raíz/keywords no representables rechazan antes de IO.
No adopta strict auto ni anuncia soporte por catálogo. El objeto público stream
se representa como texto JSON canónico sólo para native; no parser wire ni segundo
consumo/acumulador. Contenido/continuación restante conserva guards y codec2.

**Alternativas.** `generate_object` auto puede escoger tool/strict y reescribir el
schema; no satisface separación explícita. Un nuevo backend o cambio global de
defaults sería innecesario. Interpretar cualquier texto como JSON rompería agentes
textuales; aceptar objeto sin changeset eludiría reglas Ecto. No crear otro result
struct ni bump de historia: el nativo se representa con partes Text existentes.

**Migración y verificación.** Adición opt-in para major prevista, nominal intacto.
Consumidores existentes conservan Ecto-tool; custom Models sólo reciben native si
declaran supports_json_schema_output:true. Perfil no cualificado rechaza, nunca
fallback. Gate2/2 inicial con controles inválidos buffered/TCP, después integración
vacío/embeds/null/condicional/retry/agotamiento/historia/uso y negativos preIO,
consumidor TAR y review fresca antes de aceptación. Stock omite la opción false de
parallel_tool_calls en su precedencia: no se anuncia esa garantía. G2 live sigue
pendiente; evidencia y limitaciones en el registro R2.3 del checkout.

**Refusal y semántica pública.** Gate stock compara respuesta válida con la misma
respuesta más refusal wire: `Response.refusals`, contenido/objeto, finish_reason,
metadata/provider_meta/output_items son iguales en buffered y stream. Un refusal
habitual sin contenido válido falla; un refusal perdido junto a JSON válido puede
producir output validado localmente. Coordinador confirmó continuar bajo8.22/8.26,
sin prometer reconstruir señales borradas; se rechaza cualquier refusal expuesto.
Esta limitación se explicita en README/migración y exige revisión fresca del oráculo,
no parser privado ni reparación. Combinación function_tools verificada TCP con
efecto único, retry Ecto y continuación en las tres superficies.

**Corrección P2 de review fresca: configuración efectiva preadmisión.** El probe
público independiente reprodujo schema inválido seleccionado por
`before_model_request`: custom Model recibía dos requests y podía ejecutar una
tool antes de `output_retries_exhausted`. Preparar sólo al finalizar confundía un
error de configuración con datos corregibles del modelo; el rechazo del adapter
ReqLLM no protegía la frontera Model genérica.

El core prepara el schema native efectivo después del hook y antes de admitir
cada request, reutilizando el validador Tool/JSV privado mientras el schema no
cambie. `RunError.reason` es `{:invalid_output_schema, errors}` para un schema
inválido, con los diagnósticos normalizados de Tool; objeto/configuración native
malformado o `output_tools` no vacío devuelve `:invalid_output_configuration`.
No hay retry de configuración ni nueva request/efecto para ese paso. El parcial
conserva progreso anterior si el hook cambia la configuración en pasos posteriores.
Sólo datos JSON/schema/Ecto inválidos devueltos por el modelo usan retries; Ecto
del agente sigue siendo autoridad final. El cache no viaja al Model ni al historial.

Validar sólo la definición no cubre hooks; delegar a cada adapter duplica semántica
y deja custom expuesto. Migración: corregir schema/inventario en el hook, manejar
el error de configuración en lugar de esperar retries del modelo. Controles
públicos cubren tres superficies, cero requests/tools, cambios de schema por paso,
schema válido y retries de datos; los gates ReqLLM y Ecto existentes se conservan.
La corrección queda pendiente de revalidación por la misma review independiente.

### 8.30. Identidad de consumidor en runtime y snapshots (R3, 2026-09-26)

**Problema demostrado por inspección:** Server/Session cargan Store exclusivamente
por agent_id/session_id y Event publica en un topic formado sólo con ese ID.
Dos consumidores con el mismo ID y backend/PubSub compartido seleccionan la misma
conversación y el mismo canal. Crear un átomo por tenant o exigir una tabla/proceso
por consumidor no es una solución general. Las policies, single-writer y refs
confiables existentes se conservan.

**Decisión previa al código, coordinada con R4:** identidad conceptual única
`{namespace, kind, logical_id}`. Server/Session reciben `namespace` de la app:
nil (legacy) o string UTF-8 no vacío. El helper interno RuntimeIdentity codifica
`exagent.scope.v1:` + base64url sin padding de JSON `[namespace, kind, logical_id]`.
Kinds sólo agent/session; no se convierte input a átomos. Topic reutiliza ese
codec, con prefijo de tipo existente. Event añade namespace explícito; IDs locales
siguen locales y se interpretan junto al namespace. Run/emitter IDs mantienen su
generación e identidad viva; claims/attempts durables pertenecen a R4/R5.

`Store.scoped(store, namespace)` produce un descriptor único Store.Scope; el
dispatcher adapta los callbacks snapshot existentes, sin cadenas de wrappers.
Al guardar sustituye sólo el ID externo por la clave compuesta; al cargar exige
struct/tipo, codec y clave exactos antes de devolver el ID lógico. Namespace nunca
se toma de metadata/LLM/snapshot para elegir la autoridad del runtime. List y
delete se restringen al mismo espacio; nil excluye entradas scoped de sus listados.
No hay fallback hacia claves legacy ni dual-write. No cambia el codec de historia
ni la versión interna de snapshot: su campo ID conserva un string portable.

**Alternativas/compatibilidad:** callbacks con scope nativo ahora romperían todos
los Stores snapshot sin aportar atomicidad; el descriptor conserva ETS/Postgres y
los Stores custom públicos probados por consumidores y fixtures. R4 añadirá sus
operaciones atómicas con scope estructurado y una ruta explícita, sin adaptar CAS
con load/save. La compatibilidad snapshot vive mientras esos callbacks sean
soportados; se retira sólo con la retirada/migración de sus consumidores.

**Impacto/migración major:** nil conserva claves/topics existentes excepto IDs
que empiezan por `exagent.scope.v1:`, ahora reservados y rechazados antes de IO.
Esos IDs deben renombrarse explícitamente; pasar una conversación legacy a un
namespace requiere exportar/validar/importar datos, nunca búsqueda automática.
Subscribers scoped usan Event.agent_topic(id, namespace)/session_topic(id,
namespace); consumers agrupan por namespace+ID. La app sigue resolviendo refs,
autenticación, ownership de procesos y autorización; esto no impide invocar el
backend directamente ni añade claim distribuido.

**Verificación prevista:** mismo ID en A/B/nil, IDs con delimitadores y prefijos,
JSON/restore con refs confiables, list/delete aislados, payload/key mismatch,
topics/eventos y smoke de16 namespaces con cola saturada; secuencias existentes
para lifecycle/terminal/cleanup. Aceptación y límites se registran en roadmap§5.

### 8.31. Admisión de payloads Server (R3 parcial, 2026-09-26)

**Problema:** max_pending sólo cuenta entradas; una cola de dos entradas puede
retener prompts/deps arbitrariamente grandes. La historia canónica append-only
no se reduce por compaction. **Decisión mínima autorizada:** opciones Server
max_input_bytes (1MiB), max_pending_bytes (8MiB), max_history_bytes (8MiB), enteros
1..64MiB. Se mide `:erlang.external_size` sin compresión: `{prompt, opts}` para
entrada, `{prompt, opts_con_request_id}` por pendiente, historia para admisión.
Incluye términos deps/callbacks como representación externa Erlang, no JSON ni
RAM viva/recursos referenciados. Es comprobación postmaterialización del término
del caller, no protección del mailbox ante productores arbitrarios.

Antes de iniciar/encolar, exceso input/history devuelve error explícito con bytes
y límite; cantidad o bytes de cola devuelve queue_full sin admitir. Bytes se
liberan al desencolar; health los expone. Una entrada ya admitida se revalida al
ejecutar porque la historia puede crecer mientras espera: fallo terminal sin
request/efecto, no desaparición silenciosa. Restore sobre umbral falla startup.
No truncar historia ni confundir caller timeout con cancelación. Aumentar límites
explícitamente dentro del techo o externalizar referencias/payloads es migración.

**Límite de esta decisión:** no acota la respuesta/tool result del run actualmente
en vuelo ni convierte snapshots en streaming. R3.4 permanece parcial hasta
decidir/demostrar una frontera de salida propia que preserve los efectos
confirmados; límites R1 stream64KiB/1MiB/4096 se conservan. Un guard sólo al run
siguiente no se anuncia como cota total de retención. No nuevo ContextLimits ni
alteración del core por esta decisión. Gates exacto/uno más, bytes en cola y
liberación/deadline, más secuencias existentes.

### 8.32. Retención propia postdecode y efectos con payload omitido (R3.4, 2026-09-26)

**ADR escrito antes de implementar y shape aprobada por coordinación; nueva
implementación bajo verificación, review independiente pendiente.**
La reproducción pública se volvió a ejecutar con el runner aislado (label
`r34-output-gap-repro`, exit0): una tool devuelve65536 bytes después de un efecto;
Server configurado con max_history_bytes1024 conserva68792 bytes, hace dos requests
y devuelve éxito. El control sólo protege la admisión siguiente. El core publica
Response antes de after_model y envía el ToolReturn íntegro antes de after_tool;
limitar únicamente Server o el valor individual deja esas copias y los agregados
sin protección. El bridge core→Server tampoco espera confirmación de consumo.

**Beneficio/alternativas:** una frontera común del loop cubre sync, stream_text,
run_stream y Server sin otro framework ContextLimits. Rechazar sólo al guardar
perdería la evidencia de efectos; truncar strings silenciosamente inventaría un
resultado; rollback/retry no revierten IO. Se descarta asumir que Usage custom es
pequeño: por decisión coordinada, también se comprueba y se marca su omisión.

**API y unidad:** `max_payload_bytes` P por definición/run, default1MiB,
y `max_history_bytes` H, default8MiB, enteros1..64MiB. Server transmite el mínimo
entre su H y el de la definición como
restricción propia, no ampliable por chat opts. Son bytes externos Erlang sin
compresión (`:erlang.external_size`), no tokens, JSON, factura ni RAM. P mide
Response/ToolReturn completos, no sólo content; H mide historia canónica completa.
La proyección compactada no libera historia. Entrada inicial/historia restaurada
y proyección tras hooks se comprueban antes de request/tool admission. La historia
confirmada no se elimina para acomodar nuevos datos.

Antes de aceptar una Response con calls se exige espacio para la Response y una
reserva de resultados de todas las calls. La reserva permite conservar IDs/nombres,
status y omisión aun si todas terminan con payload enorme. Si no cabe, cero tools
admitidas. Se resta de H el tamaño de historia+Response+Request de resultados
vacío y se divide el resto entre todas las calls, con slot máximo P. Cada slot
debe alojar el ToolReturn marker con IDs/nombre más4096 bytes de Usage y128 de
margen para números/status/overhead. La suma conservadora de tamaños individuales
incluye un byte de versión EFT por slot; no depende del orden de llegada ni descarta outcomes
confirmados cuando un hermano agota el presupuesto. Un error detiene el loop tras
recoger el batch admitido; timeout conserva confirmados y los demás quedan unknown.

**Shape:** Response y ToolReturn añaden `payload_omitted`, nil o mapa
JSON validado `{"version":1,"boundary":...,"bytes":N,"limit":L}`. Una Response
rechazada antes de efectos se conserva sólo como diagnóstico acotado, sin contenido
ni continuación ejecutable; nunca se ofrece como respuesta completa. ToolReturn
mantiene identidad y status real (succeeded/failed/unknown/etc.), `content: nil`
y marker cuando no se retiene el valor. Si sólo se omite Usage, el contenido que
cabe se conserva y el marker tiene boundary usage. La presencia del marker invalida el uso
del contenido como resultado, no el efecto. RunError terminal
`{:retention_limit_exceeded, %{boundary: ..., bytes: N, limit: L}}` no contiene el
original; no retry correctivo ni otra request tras omisión. Se revalida después
de hooks sin borrar la confirmación previa si el hook falla o infla el resultado.
Incomplete/unknown no se convierten en completos por caber dentro del límite.

Cuando una herramienta propaga el fallo de un hijo contabilizado en el mismo
árbol, el padre conserva `{:tool_execution_failed, nombre, causa_del_hijo}`
dentro de su presupuesto de error. Incluir el `RunError.partial` del hijo
podía agotar ese presupuesto solo por el tamaño de su historial y ocultar la causa.

El constructor `Coordination.delegation_tool/2` valida las claves de su
configuración antes de generar el esquema y el descriptor durable. Una errata
en `:prompt_arg` publicaba otro nombre y dos valores de una misma opción
dejaban ambiguo el límite solicitado al hijo. El host combina sus valores
por defecto con `Keyword.merge/2` para expresar cuál prevalece.

**Accounting/control:** Usage tiene un límite postdecode fijo de4KiB para el
registro por operación. Si excede, se retienen únicamente las dimensiones/coste/
calidad/availability canónicas que quepan y un marker versionado de omisión;
details arbitrarios se omiten explícitamente. Una dimensión numérica que no cabe
se vuelve nil/unavailable (o partial si existe subtotal anterior), jamás cero.
Los contadores HOST permanecen exactos; no repricing ni doble suma de hijos.
El original tampoco entra en Scope, errores, progress, eventos ni snapshots.
Scope comprueba también la combinación de snapshots parciales de la misma request;
no basta que cada actualización individual quepa. También comprueba el agregado
Scope/Server y los costes del estimador dentro del resumen completo4KiB, no sólo
el tamaño de cada número. Al omitir se priorizan input/output/cache_read/cache_write/
reasoning, total y coste; cada dimensión se conserva si cabe con su availability
original, sin confundir aliases canónicos con metadata arbitraria. Server conserva
el output/efecto del run confirmado pero devuelve error si su agregado excede;
su Usage marcado bloquea nuevas admisiones hasta reconciliación explícita/reset.
Esto requiere pruebas focales de R1.5 y codec de omisión; accounting v1 y
continuation2 no cambian de significado. Los datos de control/error tienen una
reserva finita de65536 bytes separada de H. Los errores conservados se limitan
a4096 bytes; mayores se sustituyen por el error de retención con cifras, sin causa
original. El resultado publica `retention.version:1`, `measurement:
:erlang_external_term`, `history_bytes` y `data_bytes` exactos (EFT de Map.take
output/messages/new_messages/pending_response/usage), más P/H/control_reserve_bytes.
Esa proyección satisface **2H+P+65536**; no significa total≤H. Una Response parcial
stream añade overhead fijo a sus P bytes de texto. Event exporta cifras con
allowlist y representa el error con boundary/bytes/limit, no como término opaco.

**Perfil y límites de responsabilidad:** definiciones, modelo vivo stateful,
deps/callbacks y recursos de app no forman parte de la métrica de datos públicos;
no se promete sandbox del código confiable. Sí quedan dentro historia, output,
pending response, usage, error y payloads de progreso/evento. Bridges propios
usan confirmación correlacionada para no acumular snapshots con consumidor lento.
PubSub/subscribers externos son propiedad de app. La cota de copias propia debe
enumerar loop/batch/Scope/RunStream/Server y serialización; no llamar RAM a la suma
de bytes externos. R1 conserva una vista stock, chunks64KiB/total1MiB/4096 y cleanup;
el objeto upstream ya decodificado y la devolución de una tool pueden materializarse
antes del check. Esa limitación no permite retener el original rechazado.

**Copias del perfil:** los frames protect/try pueden conservar estados de pasos
anteriores; con S pasos, no se promete una sola copia H. Cada estado del loop
guarda una historia H y una proyección≤H; cada
snapshot público puede serializar hasta2H por messages/new_messages aunque BEAM
comparta listas/binaries. RunStream conserva una última proyección y un evento
pendiente; el ACK de progreso existente se conserva. Server ahora confirma por
GenServer.call el consumo de progreso/evento/delta antes de producir el siguiente,
por lo que una suspensión del owner bloquea su worker. Batch usa C tasks simultáneas
(default Task.async_stream: schedulers_online), cada una con contexto/historia H;
el conjunto de slots de resultados confirmados/finales tiene suma≤H por vista.
Scope guarda registros de operaciones, no sólo un agregado: cada Usage por
operación≤4096; su número depende de requests/batches admitidas y, en delegación,
de los nodos del perfil. La cota se expresa con esas concurrencias/conteos, no como
memoria universal independiente del escenario. Resultados entregados a callbacks/
caller, mailboxes PubSub y definiciones/modelo vivo son propiedad de aplicación.
El perfil medido usa identidades confiables cortas, sin delegación,3×8 streams;
máximos/cleanup en el registro R3.4. El margen para Event con duplicación/escapes/
envelope es16×(2H+P+65536), contrastado con tamaño EFT, no RSS.

**Migración major:** manejar error terminal y marker de payload antes de consumir
content; externalizar resultados grandes mediante referencias o configurar límites
finitos mayores. No reejecutar efectos por faltar su payload. JSON/snapshot deben
preservar el marker y rechazar versiones desconocidas. Server snapshot pasa a4
con lectores1/2/3 y rechaza marker Usage declarado en versiones anteriores. Un
lector snapshot3 rechaza4 en lugar de borrar la omisión. Message JSON emplea
discriminadores `tool_return_omitted_v1`/`response_omitted_v1` para datos omitidos:
los lectores anteriores también rechazan esos nodos en un historial suelto. Usage
añade marker opcional en su mapa; accounting1/continuation2 permanecen intactos.
Restore no
ejecuta tools y revalida presupuesto antes de admitir otra interacción. Native
Ecto, envelope y continuation guards siguen intactos. Una admisión inicial que no
puede añadir el prompt conserva la historia previa que sí cabe. Hooks proyectan
request_messages o transforman la última Response antes de efectos; no pueden
borrar/modificar historia ya confirmada para liberar espacio.

**Oráculos previos:** exacto/+1 para P/H/Usage y reserva, cero efectos antes de
admisión, un efecto confirmado sin replay, batch con varios oversized/completados/
timeout, inflación after-hooks, input/history/compaction/restore, error sin original,
paridad de cuatro superficies y roundtrip de marker. Consumidor lento y carga
finita usarán umbrales escritos antes de ejecutar; gates foundation se reutilizan.
Aceptación R3.4 requiere implementación, evidencia de tamaños/copies/cleanup y
review independiente. Esta propuesta no cierra R3.4 ni amplía R4/C7.

**Bugfix de review R3.4 (2026-09-26):** los probes independientes demostraron cuatro
incumplimientos de este contrato: causas monitor de210KB publicadas por RunStream/
Server, error de estimador210KB retenido como `record_result` del ledger, un hook
que inyectaba `pending_response`210KB en datos públicos y nil omitido convertido en
el string `"nil"` por JSON. Se reutiliza `Retention.reason/1` antes de publicar el
crash o enviar el resultado contable al ledger; los duplicados devuelven el mismo
resultado acotado sin recalcular precio. `pending_response` es estado interno
confirmado del runtime, no una segunda Response transformable: se restaura desde
ese estado al validar hooks, manteniendo la transformación legítima de la última
Response. El nodo omitted-v1 codifica su content:nil como JSON null; el codec
legacy permanecía igual en esa versión. Son correcciones de8.32, no otra versión ni contrato.
Desde el 2026-11-19 todo `ToolReturn` con `content: nil` se escribe como JSON
`null`, según «Resultados nulos de herramientas en historial persistido».
Limitar sólo la proyección final dejaría el original retenido en Scope/bridges;
validar la Response canónica sin normalizar el pending paralelo dejaba el escape.
No cambia status, partial, resultados confirmados, disponibilidad/calidad ni el
subtotal host del último progreso ante muerte abrupta; no se inventa contabilidad
posterior a ese progreso. No hay migración adicional: conservar marker y evitar
replay sigue siendo obligatorio. Doce regresiones permanentes y los seis probes
independientes verifican límites, controles pequeños, duplicados/no repricing,
cleanup, transformación válida y roundtrip snapshot4; revalidación independiente
aceptada sobre source05a02459/TAR8775e665 en el registro R3.4.

### 8.33. Primitivas de continuación por registro (R4)

**Problema demostrado:** Store guarda snapshots por sustitución incondicional;
dos owners pueden guardar la misma revisión y un ACK perdido no identifica la
operación confirmada. Un snapshot no demuestra permiso para repetir una tool.
**Beneficio:** una unidad atómica con snapshot existente, ejecución y receipts
permite al futuro R5 reclamar progreso e inspeccionar incertidumbre sin procesos.

**Decisión:** callbacks opcionales capabilities/load_record/transition/scan_records;
Store.Scope proporciona namespace confiable y kind/id usan RuntimeIdentity. JSON
record_version1 contiene snapshot validado por sus lectores existentes, ejecución
mínima/referencias/progreso JSON, revisión CAS independiente y receipts. Cada
comando incluye record_id de lifetime generado por host: no inferir create de una
referencia vieja. Start de datos permite nueva ejecución tras terminal, preserva
revisión/fence y proyección terminal en receipts; no ejecuta ni reanuda un run. Reducer
cerrado, pequeño y sin callbacks ejecutables; claims cambian owner/attempt/fence y
no reinician progreso. Persistir begin_effect antes de IO y outcome después; lease
expirado permite recuperación, jamás replay. Un marker sin outcome exige estado
uncertain y reconciliación explícita. Actor/payload/revisión esperada se ligan al
operation_id mediante canonical JSON v1 (objetos ordenados; 1 distinto de1.0).
El host autoriza actores; estos bytes no autorizan ni resuelven módulos/secretos.

**Representación:** una fila key/data que puede contener snapshot legacy
o envelope, nunca dos copias autoritativas. Callback recibe key estructurada;
adapter usa codec R3. Loads legacy también rechazan envelope para impedir que un
Server aún no integrado ejecute desde su snapshot; list legacy los omite. Lectura
explícita load_record es inspección, no permiso. Mutaciones legacy rechazan envelope
bajo la misma exclusión.
ETS serializa en su owner; Postgres bloquea fila en transacción, create usa unique
key y DO NOTHING RETURNING. Sin false CAS load+save, tabla por frame, event sourcing
ni motor de jobs. DDL es propiedad de app; G3 real permanece bloqueado.
Consumidor concreto de compatibilidad: framework evals usa tid ETS sin GenServer.
Conserva snapshots-only mediante CAS legacy acotado, nunca declara continuación;
se retira sólo al retirar explícitamente esa API de snapshots con migración.

**Tiempo/retención:** UTC ms dentro del lock gobierna deadline/expiry/lease, nil
expiración admitido. Progreso de tiempo activo/presupuestos se conserva al claim;
el futuro R5 debita tiempo activo sin contar espera humana. Límites8MiB/256effects/
1024receipts rechazan exceso y no expulsan evidencia activa. Admisión reserva
receipts/bytes para cierre mínimo y reconciliación; no promete que cualquier futuro
payload quepa. Cancel de datos con intento en vuelo produce uncertain. Sólo terminales pueden
borrarse; borrado por namespace devuelve progreso, exige quiescence host y no
promete atomicidad global. Un lifetime borrado no puede ser reutilizado por el host;
anti-reuso histórico sólo cubre evidencia retenida, no historial eterno tras borrado.

**Impacto/migración:** API experimental aditiva para v2; snapshots-only conservan
lectores y rechazan continuación antes de efectos. Snapshot legacy no se convierte
en ejecución automáticamente. Importar con writers parados, backup, validación de
identidad y configuración explícita; jamás fallback tras corrupción. Dirty/retry es
un seam opt-in de datos independiente del RuntimeCheckpoint actual, sin cambiar
Server/Session/run. R5 integra pause/decision/resume, autoridad/config y contabilidad.

**Verificación:** matriz previa en `docs/development/r4-implementation.md`, carreras
con barreras, crash intent/efecto/save, ACK perdido, owner obsoleto, corrupción,
límites y namespace. SQL fixture sólo verifica protocolo; G3 permanece pendiente.
La integración sobre R3.4 conserva íntegros Snapshot4, omitted-v1, Usage marker,
accounting1, continuation2 y envelope1; usa lectores públicos sin duplicar codecs.
Gates nuevos y revisión integrada se registran en
`docs/archive/2026-09-26-r4-integration.md`; no equivalen a C7 implementado.

#### Corrección P2 de reserva (2026-09-26)

**Problema reproducido antes del cambio:** el Store público admitía un create a
`max_bytes - 4224` con continuation_id/run_id válidos de512 bytes U+0001. Cancel
mínimo fallaba `record_limit`, dejando ready; el control ASCII cancelaba. La
reserva fija ignoraba que JSON expande esos IDs hasta3072 bytes y los duplica en
cada receipt. También claimed sin efectos reservaba sólo un receipt, insuficiente
para recover→cancel al límite de cardinalidad.

**Decisión y prueba de cota:** reservar `n = pendientes + 1 + claimed?1:0` pasos
(terminales0). Cada paso cobra un objeto singleton receipt codificado con los IDs
reales de ejecución, IDs nuevos actor/operación de512 U+0001 (máximo JSON6×),
digest64, attempt_id null y los nombres más largos de cleanup/state de9 bytes.
La revisión del receipt usa `revision+n`; el contador fence usa su anchura en
`fence+n`. Se añaden128 bytes por paso para crecimiento de estado, campos owner
a null, marcador outcome mínimo `{status, data:null}`, running→confirmed y
crecimiento decimal de revisión, más19 para updated_at. Un outcome mínimo usa el
status conocido real (hasta validation_error), nunca sustituye un outcome mayor.
Los IDs owner/attempt ya están cargados en el registro admitido; cleanup los
libera y no los duplica en receipts. Claim sí persiste attempt_id y pasa admisión
completa antes de confirmar. No hay reducción de IDs, intents, args u outcomes.

Cada paso cleanup consume al menos una reserva; los horizontes revision+n y
fence+n no aumentan, ni los IDs de ejecución cambian. Por ello la nueva entrada y
su crecimiento caben en la reserva liberada y la restante sigue siendo suficiente.
Recover sin efectos conserva un paso para cancel/expire; cancel/recover con
efectos conserva reconciliación por pendiente y cierre. Outcome conocido permite
finish; unknown libera owner y conserva reconciliación. Mantener snapshot/progress
no crecientes y outcomes mínimos es la garantía, no payloads futuros arbitrarios.

**Dominio temporal aplicado:** todos los UTC ms del envelope/comando/reloj están
entre0 y9223372036854775807 inclusive (signed64 no negativo, compatible con el
bigint de reloj SQL). Un reloj fuera de dominio devuelve invalid_time antes del
reducer; deadline/expiry/lease y registros fuera de dominio se rechazan por sus
validadores actuales sin write. No se finge cota para enteros futuros ilimitados.
Revision/fence siguen enteros exactos sin wrap/reset y reservan crecimiento decimal.

**Alternativas/impacto/migración:** aumentar4224 por otra constante sin medir IDs
repite el defecto; ampliar8MiB, truncar datos o ignorar errores viola el contrato.
La API R4 aún no publicada conserva schema1/errores, con admisión más estricta:
puede rechazar registros antiguos cercanos al cap, claimed con1023 receipts o
timestamps fuera de dominio. No hay coerción/fallback ni migración automática de
esos datos: validar backups antes de importar; una copia experimental afectada
necesita remediación explícita por su host con writers detenidos, sin perder
evidencia. No se declara compatibilidad de importación con registros que violan
la reserva corregida. Verificación causal y fronteras públicas en
`test/exagent/continuation_cleanup_test.exs`; evidencia en
`docs/archive/2026-09-26-r4-cleanup-reserve.md`. Review aislada cierra P2 en sourceb3498467;
la aceptación integrada, G3 y C7 son gates separados.

### 8.34. Aprobación persistida en el loop existente (R5, 2026-09-26)

**Dirección aprobada antes de runtime; implementación en curso, no aceptación C7.**
El callback ask actual bloquea un proceso; el batch sólo recoge ToolReturns y la
delegación trata cualquier ok como output final. Añadir paused sólo a Permissions
perdería el cursor, permitiría a Server drenar otra solicitud y no sobreviviría una
VM nueva. La solución extiende el mismo loop/result y la fila atómica R4 con frames
data-only; un writer efímero serializa transitions y desaparece al esperar al humano.
La propuesta concreta, firmas previstas, tabla de estados y oráculos están en
[implementación R5](../development/r5-implementation.md).

**Primer contrato R5.1.** El reducer añade pending/denied y pause/decide. Pause
requiere owner/fence/lease, ningún efecto unresolved y mapa de aprobaciones exactas.
Cada aprobación version1 liga ID, run/call/tool, args efectivos, schema hash,
definition/policy y digest canónico; decisión almacena actor host/UTC. Aprobar una
de varias mantiene pending hasta aprobar todas. Denegar termina el run como denied,
sin inventar ToolReturn exitoso ni deshacer hermanos confirmados. Cancel/expire
cierran pending; expire exige deadline/expiry UTC alcanzado. Claims sólo desde ready.
El snapshot4/record1 y los codecs anteriores se mantienen; progreso R5 identificado
por sus versiones se valida, nunca se interpreta como código o autoridad.

`Continuation.get/2` consulta; `decide/4` recibe store scoped, id, approve/deny/
cancel/expire y opts host con lifetime/revisión/operación/actor y authorize obligatorio.
Approve/deny además exige approval_id y payload_hash. La autorización ocurre antes
de Store mutation; el reducer liga actor/payload/revisión al receipt, no autentica al
humano. Decisión idéntica con operación idéntica es idempotente; opuesta o payload/
actor cambiado conflictúa, revisión vieja con operación nueva conflictúa. El ACK
prueba commit, no permiso de ejecutar. Expiry nil explícito es válido.

**Tiempo/autoridad/recuperación.** Restore exige definición/deps/modelo/policy host
y autoridad ancestral original intersectada con actual. Modelo stateful e inventario
seleccionado por hooks requieren datos/codec host explícitos y fingerprints; no
sustituirlos por la plantilla actual silenciosamente. Camino run_child sin descriptor
durable rechaza antes de su IO; delegation_tool conserva un descriptor confiable.
Contadores host y ledger cualificado se restauran por identidad sin repricing ni
doble suma. Cada intento debita conservadoramente saldo activo antes de IO; sólo
checkpoint confirmado devuelve remanente medido. Crash anterior a checkpoint pierde
reserva, no reinicia saldo. UTC transcurre en espera humana, tiempo activo no.

Begin_effect confirmado + revalidación evitan despacho conocido obsoleto; no pueden
impedir pérdida de fence entre ACK y API externa. Ese caso es incierto, con journal/
reconciliación, nunca exactly-once ni retry por lease. Cota/reserva R4 se revisa para
pending/decisiones/cierre; outcomes grandes no borran intents ni autorizan replay.

**Alternativas/impacto/migración.** Callback bloqueado, replay del prompt, otro motor
de workflows y filas separadas por frame no satisfacen el objetivo de recuperación
acotada. La major añade status paused al resultado común; consumidores discriminan
status en vez de asumir ok=output. run! actualmente extrae output, por lo que paused
debe producir error explícito en esa conveniencia, documentado antes de habilitarlo.
Server guarda en la misma fila, bloquea cola durante pendiente y stream termina;
resume abre nuevo intento correlacionado. Session.pause sigue controlando turnos,
no se confunde con aprobación. No publicación/bump ni durabilidad SQL demostrada.

**Oráculos.** Primero API administrativa+CAS con actor/args/hash/revisión, competencia,
nil expiry, reserva exacto/+1 y cierre. Después API run/resume real con diarios y
barreras, VM nueva desde bytes con fixture disco test-only, batch/delegación y
contabilidad/cleanup, muerte de owners/ACK perdido/dirty/reconciliación, Server y
stream. R5 no se acepta por reducer verde; revisión fresca y gates integrados siguen.

#### Payload de checkpoint y retención C7 (dirección aprobada, verificación pendiente)

El comando dirty incluye historia/frame, por lo que no es metadata de control.
Meterlo en64KiB limitaría artificialmente C7; guardarlo fuera del resultado perdería
el retry one-shot al terminar su proceso. Se añade `max_checkpoint_bytes` J,
entero1..8388608 EFT, default8388608. Se mide el **token entero** (versión,
namespace/id, revisión esperada y comando exacto), no sólo payload/command. Store
se recibe por separado en `Continuation.retry_checkpoint/2`; nunca va en token.
`continuation_checkpoint` forma parte de `retention.data_bytes`, con cifra propia
checkpoint_bytes/J. La cota pública C7 se extiende a **2H+P+J+65536**; la ejecución
ordinaria conserva2H+P+65536. Reason sigue≤4096 y eventos sólo llevan ref/cifras.
No se serializan handles, deps ni callbacks. La app mantiene secret-free los datos
que selecciona su codec host; JSON no detecta secretos introducidos como strings.

EFT y JSON son presupuestos separados: el token≤J puede fallar todavía el cap
record JSON8MiB, su reserva cleanup y las cardinalidades R4. Antes de IO, el writer
serializado proyecta el comando begin_effect exacto mediante el reducer puro y un
outcome mínimo para **todos** los intents propios en vuelo. Comprueba token EFT y
Record encode+reserva JSON. La proyección no concede un claim: Store aplica después
CAS dentro del lock; una carrera administrativa invalida la revisión y frena IO.

La reserva conserva IDs reales, status más largo y marker de omisión, y carga por
tool en vuelo una Usage de reserva con4096 bytes de control en details en su
contribución al ledger. El codec Message existente no serializa Usage contribuida
dentro de ToolReturn: ese uso vive en el ledger, sin cambiar omitted-v1 ni duplicarlo
en el historial. Se reserva también
aggregate snapshot y cambio de uso modelo; el mínimo modelo necesita Response
omitida con uso y no un modelo vivo serializado. La reserva es deliberadamente
conservadora: Usage real ya está limitada a4096 EFT, mientras los4096 caracteres de
control del placeholder se expanden6× en JSON, más los campos canónicos y el escape
adicional del historial JSON embebido. IDs/revisión/fence/receipts se miden o reservan
con las reglas R4, sin expulsar evidencia. La prueba exacto/+1 debe mostrar tanto
token envuelto como JSON+reserva y decisiones concurrentes; no se acepta una suma
de subtotales que omita alguna copia o slot.

Tras un efecto cuyo outcome no cabe, preservar status/IDs/Usage con omisión explícita
`boundary: checkpoint` (omitted-v1/snapshot4 conservados) y error terminal; ausencia
de content no convierte un efecto confirmado en unknown. Modelo sin estado/frame
representable se expone para reconciliación, sin sustituirlo por la plantilla ni
repetir su IO. Fallo de persistencia conserva un único comando/token exacto≤J para
retry; retry no entra al loop ni interpreta un receipt viejo como permiso nuevo.

Copias propias: writer tiene un record R y un comando dirty≤J; las capturas y
serialización son postmaterialización, no cota hard RAM. R se mide en EFT aparte:
JSON≤8MiB **no** demuestra R≤8MiB EFT. Hay un mensaje síncrono por cada una de C
tasks activas y uno por root; cada mensaje puede referenciar el estado acotado del
run, como en8.32. Scope conserva N operaciones de Usage≤4096 más identidades;
restaurarlas no repricia ni duplica hijos. Frames protect/try de S pasos y callbacks
host mantienen las mismas salvedades de8.32. La aceptación requiere medición de R,
copias/tamaños propios y cleanup, no sólo el bound del resultado público.

#### Vertical root bajo revisión, todavía no C7 completo

La implementación parcial añade run/resume/resume_stream con writer efímero,
snapshot4+frame1 root+ledger1 y consulta/decisión/retry/recover/reconcile por Store.
Los tests públicos cubren proceso terminado durante espera, VM nueva desde bytes,
batch con hermano confirmado, dos resumers, ACK perdido antes/después del efecto,
tiempo activo conservador y contabilidad sin repricing. Delegación durable,
Server/Session y aceptación integrada siguen pendientes; el árbol no se aplana en
un subtotal raíz para simular que ya funciona. run_child durable sin descriptor se
rechaza antes de IO del hijo en este estado intermedio.

`Model.validate_resume/4` es un callback opcional para ejecución ordinaria pero
obligatorio para C7: preflight sin IO de historia/codec/binding con modelo e
inventario host. Sin callback, modo durable rechaza antes de Model/tool IO. Test
acepta el historial lógico común; ReqLLM reutiliza exactamente configuración,
schemas, options y context del adapter stock, terminando antes de invoke. No añade
parser wire ni segundo backend. El codec host dump/load de modelo sigue siendo
explícito; no se serializa el struct completo. Restore comprueba fingerprints de
tools/output, referencias y límites, conserva opciones de Regex de las restricciones
originales y rechaza estado desconocido/omitido. La extensión es aditiva: Models
externos ordinarios siguen funcionando; para C7 deben implementar este preflight.

El claim R5 admite restricciones UTC/activas adicionales que sólo estrechan las
guardadas. El saldo activo ya gastado se descuenta antes de estrechar el límite;
un claim debita todo el saldo disponible. Refund mide tiempo monotónico del intento
y el reducer cobra también la espera de persistencia hasta el reloj UTC del lock;
repetir un receipt no vuelve a cobrarla. Durante pending confirmado no hay débito.
run_id se conserva y cada claim crea attempt_id nuevo expuesto en el resultado.

En la entrada de `run/3` y `resume/3`, un plazo monotónico en texto podía
desaparecer al tomar el mínimo con el vencimiento de la concesión. A la
inversa, un plazo monotónico válido podía ocultar un `deadline_at` mal
formado. Se comprueban los valores suministrados antes de admitir el run
durable o restaurar su registro. Un plazo monotónico admite enteros negativos
porque el origen del reloj lo elige la VM. Para migrar una configuración que
leía milisegundos del entorno, la aplicación debe interpretar el texto y,
si representa una duración, sumarla a `System.monotonic_time(:millisecond)`.
[Reloj monotónico de Elixir](https://hexdocs.pm/elixir/System.html#monotonic_time/1)

#### Correcciones de review raíz: bindings y frontera confirmada

Los probes públicos independientes sobre source6a65 mostraron cuatro P2: el hook
podía cambiar1→1.0 bajo una aprobación del entero; cursor/outcome corruptos podían
saltar una tool; el fingerprint native intentaba codificar el módulo Ecto; y límite
actual de tools0 no invalidaba una reserva histórica1. La reproducción owner
conserva cinco rojos (dos del grupo frame) y controles positivos antes del cambio.

La aprobación se compara por digest canónico completo reconstruido, no igualdad
numérica coercitiva. La reserva histórica se valida sin debitarla otra vez contra
los límites actuales de todos los ancestros. Native fingerprint usa schema/config
JSON, nunca el módulo ejecutable, y la validación local se prepara antes de consumir
una Response restaurada. Ecto sigue siendo autoridad final y sus retries consumen
requests nuevas; el probe de recovery native antes excluido se reactiva.

El cursor debe concordar con historia abierta/cerrada, batch reservado, aprobación
aún no resuelta y operación Model confirmada. El journal Model liga índice de
historia, paso, respuesta y estado JSON del modelo mediante hashes; un frame no
puede fabricar un resultado sólo porque su ID parezca conocido. Cada outcome de
tool se liga en ambos sentidos a intención, call hash original, schema, args
efectivos/aprobación cuando corresponda, status y hash del resultado retenido.

Se conservan las dos fronteras R3: resultado raw confirmado antes del after-hook,
y resultado final después. `runtime_outcome_version:1` lleva fase explícita
raw/final, raw_hash y result_hash; igualdad de hashes no implica finalización.
`finalize_call` sólo actúa desde raw confirmado con owner/fence vigente y conserva
intención/status/raw_hash. Fija result_hash y frame en la misma transición atómica;
otra transformación con operación nueva se rechaza y sólo el replay exacto del
receipt es idempotente. Si el owner muere, se reutiliza el último resultado
realmente confirmado y retenido (raw o final), sin repetir efecto ni after-hook.
Omisión sigue siendo explícita, no un resultado completo inventado.

Para resoluciones sin despacho existe `resolve_call`: crea evidencia pre_dispatch
confirmada para denied/validation_error/not_executed; unknown conserva incertidumbre
cuando no hay prueba de no-despacho. Nunca sobrescribe un intent running/confirmed
ni admite succeeded/failed fabricados. No añade Store callback, tabla o motor.
La reserva distingue runtime model/tool de datos R4 genéricos: incluye crecimiento
de hashes/fase, longitud de finalize_call y dos receipts para tool running (raw y
final). El horizonte baja en cada confirmación; datos genéricos R4 mantienen su
reserva anterior. Exacto/+1 de bytes JSON y cardinalidad, con actor escapado, prueba
que raw→final→finish cabe sin expulsar identidad ni resultado previo.

Migración de este prototipo aún no aceptado: frames/outcomes anteriores sin prueba
coherente se rechazan al reanudar, no se adivinan ni reejecutan. Snapshot4,
omitted-v1, accounting1, continuation2 y envelope1 mantienen sus versiones. La
evidencia final/revalidación vive en el registro R5; estos fixes no aceptan el árbol,
Server/Session completo, SQL durable o C7 integral.

#### Continuación del árbol: dirección aprobada, implementación no aceptada

El relevo de la raíz corregida demuestra una frontera concreta: `Scope.export`
rechaza más de un nodo y `Frame.restore` sólo rehidrata la raíz. Quitar ese guard
aplanaría permisos, presupuestos y costes de ancestros; repetir la callable de
delegación perdería la distinción entre trabajo confirmado y pendiente.

La extensión aprobada conserva el loop, writer y fila CAS únicos. El formato de
árbol usará **frame_version2/scope_version2**, rechazados por lectores root-only.
El lector de frame1/scope1 se conserva sólo para la raíz parcial ya aceptada y sus
checkpoints existentes: valida primero todos sus bindings originales; no interpreta
campos de árbol en un registro antiguo. No se añade un modo público alternativo;
el escritor de árbol emite únicamente la versión nueva. Snapshot4, omitted-v1,
accounting1, message continuation2 y envelope1 no cambian.

El ledger2 identifica nodos por run_id/parent_run_id y cada operación por su nodo
y tipo/ID; guarda Usage ya cualificado **por ancestro**, no subtotales de hijos
sumados otra vez. La restauración exige el árbol confiable reconstruido completo,
IDs únicos, un único root, sin ciclos/huérfanos, y correspondencia exacta de padres.
Los contadores se contrastan con operaciones y reservas de batches. Restaurar no
invoca estimadores ni debita reservas otra vez; las restricciones originales y
actuales de todos los ancestros se intersectan antes de nuevas admisiones.

`delegation_tool` tendrá descriptor host opt-in con builder/opts y referencias/
codec de hijo; bytes guardados contienen sólo identidad/fingerprint/args efectivos.
El builder rehidrata configuración, nunca se repite la callable padre. Una
delegación es cursor compuesto con journal enlazado a su hijo, no un efecto externo
confirmado inventado. La raíz publica paused sólo al recolectar todos sus workers
y recibir ACK; dirty/incertidumbre prevalecen. Las reservas J, JSON y receipts
incluyen todos los nodos y slots en vuelo antes de IO.

Server mantiene pending/dirty/uncertain sin drenar cola ni borrar evidencia al
reset/cancel. Session conserva por separado su control de turno y la referencia
pendiente del participante, contrastada con la fila autoritativa al restaurar;
no promete transacción entre ambas filas. Reconcile de modelo valida respuesta,
estado portable y perfil antes de efectos. Retry explícito conserva el intent
incierto original, enlaza un intento nuevo y entrega la clave de idempotencia host
a la callable/proveedor; esa clave no demuestra deduplicación externa.

La migración major conserva status paused como no-final. La verificación exigida
incluye hijo ask+hermano confirmado, cambios de todos los ancestros, no repricing,
corrupción de grafo, cancel/restart, incertidumbre Model y los límites del árbol.
Esta dirección y el trabajo preparatorio no levantan el guard root-only ni aceptan
C7: el gate público integrado y la revisión independiente siguen pendientes.

**Reset conversacional atómico.** El oráculo Server terminal→reset reprodujo
`atomic_record_required`: el WIP llamaba al writer legacy sobre un envelope. El
comando `reset_snapshot` usa la misma revisión CAS y sólo se admite en estados
completed/denied/expired/cancelled sin efectos inciertos. Conserva íntegra execution
(incluidos frames/efectos) y receipts, cambia el snapshot vacío con revisión nueva
y no ejecuta un run. Un fallo retiene el token exacto y bloquea mutaciones/cola
hasta retry de persistencia; un receipt repetido no reinicia ejecución. El modelo
confirmado se conserva igual que en reset ordinario. No convertir el envelope en
snapshot legacy ni borrar/recrear el lifetime: ambas alternativas perderían
evidencia. La API reset mantiene :ok tras ACK y CheckpointError ante fallo; pending,
dirty e incertidumbre rechazan reset. El probe de restart verifica bytes vacíos y
el siguiente run, no sólo el estado en memoria.

**Terminal con historia abierta (decisión del relevo).** Deny/cancel/expire pueden
terminar el run mientras su snapshot contiene calls pendientes. Server expone
`health.status: :reset_required`, conserva cola y rechaza nuevas ejecuciones hasta
reset explícito terminal. Reset abandona la historia conversacional, no borra el
journal ni fabrica ToolReturns para cerrar un batch. Tras ACK de reset puede
drenarse la cola retenida; tras reinicio se deriva el bloqueo de la fila, no de
PubSub. Las colas siguen siendo volátiles. Dirty/uncertain jamás se convierten en
reset elegible. Se descarta cierre automático inventando outcomes.

**Session opt-in (firma aprobada; integración parcial bajo verificación).** Configuración host
`continuations: %{participant_id => %{store: scoped_store, id: agent_id}}`, sin
inferir Server de Participant.ref. `Session.continuation/2` consulta autoridad y
`Session.complete_turn(session, participant_id, reference, change)` completa
explícitamente un turno tras terminal sin unresolved. Ref versionada liga
participante, namespace/id y record_id/run_id/revisión exactos; identidad consumida
es lifetime+run, no revisión (reset no autoriza consumir dos veces). El snapshot
nuevo persiste sólo refs acotadas, jamás Store/callbacks; lectores legacy explícitos.
Se escribe Session snapshot3 con bindings; sin ellos se conserva writer2 y lectores
1/2. Máximo64 bindings, IDs EFT≤512, refs EFT≤4096 y entradas EFT≤8192; una identidad
consumida por binding sustituye la anterior sólo al completar el nuevo run actual.
No se promete deduplicación después de borrar evidencia. V3 exige guard data y
coincidencia exacta de bindings host, para que omisión/downcast no elimine bloqueo.
Consultas pre-callback y pre-commit comprueban turno/autoridad; discrepancia bloquea
sin repetir change. El callback es cálculo puro host, no exactamente-una-vez de
efectos ni garantía ante muerte VM. Entre lectura final y save Session hay una
ventana de reconciliación entre filas; restore vuelve a consultar, no CAS global.
Paused/error/dirty opt-in no sustituyen shared_state ni avanzan; sin binding los
mapas genéricos conservan semántica ordinaria. End_turn/handoff/leave no permiten
saltarse bloqueo, incluso ref local ausente tras crash. Session.pause sigue siendo
control independiente del turno. Estos contratos requieren sus pruebas antes de
afirmar implementación, y no se estabilizan sólo por esta decisión.

#### Follow-up de review Session y abort de Server (en verificación)

El probe independiente de Session mostró que, tras consumir runA, un RunError de
un intento nuevo bloqueaba una llamada pero refresh borraba el error al consultar
el terminal viejo A. Se reprodujo1/2 antes de corregir. Refresh sólo puede limpiar
indisponibilidad transitoria tras lectura válida; result_not_final, identidad
cambiada y cambio durante callback permanecen. Una indisponibilidad posterior no
sustituye un diagnóstico conocido. Se conserva el control positivo: reset de la
misma ejecución consumida no permite consumirla otra vez, pero sin un error nuevo
no impide control de turno ordinario.

`Session.reconcile_turn/3` es reconocimiento **host explícito de un diagnóstico
local**, no reconciliación de efectos externos. continuation/2 devuelve witness
versionado≤8192 EFT ligado a participante/binding, ID de diagnóstico único,
Session/revisión y referencia Store exacta. Sólo libera error local cuando la fila
actual es terminal sin unresolved y ya está consumida por esta Session. Dos
lecturas contrastan el witness. No ejecuta callbacks, no cambia shared_state,
current ni consumed, ni avanza. Dirty/pending/ready/claimed/uncertain/missing o
identidad cambiada no se liberan. Un witness del errorA no reconoce errorB aunque
la fila Store siga igual. Snapshot conserva diagnostic_id dentro del cap por
binding; el prototipo anterior sin error se normaliza a diagnostic_id:nil, pero
un error antiguo sin identidad se rechaza para remediación explícita. La app
autentica esta acción; no acredita ausencia de IO ajeno ni exactly-once. El retry
de save sigue siendo exclusivamente persistencia.

Abort Server presentó tres rojos públicos: pending quedaba pending, un efecto en
vuelo quedaba claimed, y Writer sobrevivía ownerkill dentro de un callback Store.
Writer queda enlazado al root; Server registra su PID mediante ACK efímero antes
de cualquier dispatch Store y confirma cleanup antes de cancelar. La identidad de
registro no se persiste. Dos probes adicionales con Store de commit diferido fuera
del writer demostraron que **matar al writer no cancela un create/start ya enviado**:
ambos commits podían llegar después de que abort consultase ausencia/terminal viejo.

La barrera aprobada usa la misma fila: `create_cancelled` sólo absent crea un
terminal cancelado, nunca ready, con frame `abort_frame_version:1` no ejecutable,
run_id y modelo portable previamente confirmado/host. No fabrica efectos, uso ni
approvals. El lector terminal valida refs/modelo y siguientes runs usan start
normal; resume/claim de ese terminal no se habilitan. `fence_admission` sólo sobre
terminal elegible conserva snapshot, ejecución/efectos/lifetime y añade una única
identidad de admisión abortada más receipt/revisión. Un create/start tardío conserva
expected/lifetime inmutables y falla contra esa barrera, sin reread/retry de IO.
Si la admisión ganó, Server relee y cancela sólo el run objetivo; un run ajeno no
se cancela por aproximación. Contención de datos tiene intentos finitos; ACK
incierto conserva token exacto y bloqueo, nunca :ok deducido de not_found.

J/JSON/1024 se aplican también a comandos de barrera; no expulsar evidencia para
hacerlos caber. Un create_cancelled incluye ya su receipt y es terminal sin deuda
cleanup; fence_admission es mutación opcional terminal y puede rechazar por cap.
Alternativa descartada: precrear/reclamar todo el loop dentro de Server ampliaría
su responsabilidad y duplicaría preparación. La extensión mínima conserva root/
writer/Store y no promete cancelación transaccional de APIs externas. Pruebas
antes/después commit, orden inverso, restart, ACK perdido y muerte Server siguen
siendo obligatorias antes de aceptar esta frontera; los primeros39 verdes locales
no demostraban el caso de commit remoto tardío.

**Retirada de participante con binding.** El probe público posterior reprodujo
leave aceptado seguido de snapshot3 imposible de restaurar con roster/bindings
vacíos. El binding no puede simplemente borrarse: olvidaría consumed mientras el
run aún es actual. En opt-in, leave devuelve `:continuation_binding_retained` si
la fila sigue presente; pending/uncertain/dirty continúan bloqueados. Sólo ante
ausencia confirmada sin pending/error local se separan roster y binding juntos.
Leave no borra Store ni crea un run. Quiescencia y borrado terminal explícito son
acciones host existentes; como en R4, después de borrar evidencia no se promete
deduplicación histórica. Un fallo de lectura o cambio de identidad no es ausencia.
Ordinary leave conserva su contrato. Se descarta añadir otro estado de roster
retirado/cleanup para resolver esta frontera de binding finita.

#### Integración del árbol R55 (2026-09-27, revisión pendiente)

El primer vertical integrado conserva un solo loop, writer efímero y registro CAS.
El escritor emite frame2/scope2 también para una raíz sin hijos. `children` identifica
cada nodo por run_id, padre, request/call, refs host, cursor/historia/modelo/inventario,
resultado y journal delegado. Los frames locales reutilizan los campos del codec de
nodo1; no son filas independientes ni autorizan a un lector root1 a interpretar un
árbol. El lector root1 se prueba contra bytes realmente emitidos por Frame/Writer de
la fuente aceptada f394, sin fabricar un downcast del escritor nuevo. Snapshot4,
message continuation2, accounting1, envelope1 y omitted-v1 siguen intactos.

El descriptor host reconstruye el hijo sin llamar la callable padre. La Response
padre retenida se contrasta con el journal Model y el hash de la call original;
args efectivos y fingerprint se revalidan contra definiciones host. Resultado del
hijo y ToolReturn del padre permanecen separados, con frontera raw/final y hashes
coherentes: después de raw confirmado no se repite efecto, hijo ni after-hook. Las
copias de Response/resultado necesarias para la relación padre-hijo cuentan dentro
de los límites del registro y del token, incluso al avanzar la historia padre.

Un rojo público mostró que `checkpoint` root-only rechaza correctamente mientras
un hermano mantiene IO en vuelo. Se añade **node_checkpoint**, limitado a un hijo
identificado y al owner/fence/lease actual: conserva snapshot raíz, otros nodos y
efectos, admite proyecciones del ledger compartido y valida el enlace al padre.
**delegation_outcome** confirma raw/final de un hijo completado y su resultado padre
en la misma revisión; no inserta un falso efecto externo running. Se conserva
`no_running` para checkpoint, pausa y finish raíz. Serializar admisiones Model/batch
en el writer evita capturar contadores de otro nodo antes de identificar su cursor.
Se descarta relajar indiscriminadamente checkpoint o aplanar la contabilidad.

Antes de rehidratar configuración se valida el grafo/ledger completo. Restore une
Scopes confiables, intersecta permisos/límites actuales y originales y revalida
reservas históricas de cada batch sin segundo débito. Requests propias del cursor
no se confunden con totales ancestrales. Los precios guardados por ancestro se
restauran sin estimador; sólo requests nuevas usan el precio actual. El deadline
UTC persistido de un hijo procede de su restricción explícita, nunca del lease o
saldo activo efímeros heredados: la espera humana no convierte el lease viejo en
un deadline permanente. El saldo activo de la fila sigue conservador ante crash.

Reservas proyectan los Model/tools en vuelo, copias de Usage por ancestro/nodo,
respuestas mínimas, resultado delegado/omisión, journal padre y receipts restantes.
Cada hijo aún no iniciado reserva un slot de efecto; continúan los caps256/1024 y
JSON8MiB, junto a J sobre el token completo. Un resultado hijo pos-hook que no cabe
se retiene como omisión explícita y bloquea resume, no se reconstruye ejecutando el
hook. Materialización y handles host siguen las salvedades de retención anteriores;
estas proyecciones no prometen hard RAM predecode.

Evidencia inicial: público hijo pendiente+hermano confirmado, dos hijos/profundidad2,
colisiones de call ID, precios por ancestro, límites intermedios/raíz, corrupción
bidireccional, espera más allá del lease, dos resumers y muerte de owner con
reconciliación tool en el nodo correcto. Focal integrada raíz/Scope/Server/Session:
81 pases, seed37556, exit0. La matriz de fallos/cotas y la revisión independiente
continúan; Model incierto/retry explícito y distribución no quedan aceptados por
este vertical. No bump/publicación ni cambio de ReqLLM stock.

#### Recuperación Model y retry explícito R55 (2026-09-27, revisión pendiente)

**Corrección causal de review del árbol.** El probe independiente conservó journal
Model y approval de un hijo pero eliminó nodo/ledger de forma internamente coherente;
resume repitió la primera request del hijo. Owner reprodujo3/4 antes del fix. La
validación ahora recorre también journal/approvals→nodo/request/ledger, no sólo la
dirección contraria. Un contexto virtual de hijo conserva su raíz confiable mediante
un campo interno no representable en JSON, nunca mediante una bandera persistida
que pueda desactivar validación. Probe exacto4/4 y regresión permanente verifican
rechazo preIO; no equivalen a revalidación independiente, actualmente bloqueada.

**Model confirmado por el host.** `Continuation.reconcile_model/5` recibe Response
efectiva pos-hook y `model_data` portable, más agente/config/codec confiables del nodo.
Comprueba refs, historia, inventario, roundtrip del codec, perfil/output y
`Model.validate_resume` antes de escribir; no llama Model ni after-model. Una
respuesta faltante no se infiere de la plantilla. Permite recuperar tanto un intent
incierto como un resultado conocido cuyo estado portable no quedó disponible.
Usage se sustituye por identidad de operación, sin nuevo request ni repricing de
datos confirmados. Coste faltante sigue unavailable/partial; evidencia contable
opcional exige exactamente los ancestros del request y las mismas métricas base.

**Decisión de riesgo explícita, confirmada por coordinador.** Hay dos conceptos:
incertidumbre activa que bloquea cursor, y evidencia histórica incierta retirada
de ese bloqueo sólo por autorización host inequívoca. `get/2` devuelve bindings en
`retryable_effects`. `retry_effect/4` exige ese binding, actor/authorize, operación,
revisión y `accept_duplicate_risk: true`, junto a key host no secreta ASCII visible
de1..512 bytes. El enlace conserva literalmente intent/outcome originales e identifica
el nuevo efecto. Se liga al receipt exacto de autorización, incluyendo namespace,
lifetime/run/nodo/efecto, intent hash, actor, revisión y key; ciclos, huérfanos,
cambio de key de una cadena ya keyed o mutación del enlace se rechazan.

La decisión no ejecuta IO. Resume necesita claim y begin_effect ACK frescos; el
replay de un receipt nunca los sustituye. Model persiste frame/contador/intent en
una sola transición extendida begin_effect, evitando un estado intermedio ambiguo
de request admitida sin intent. Su input efectivo portable (proyección, instrucciones,
settings de generación, inventario y fingerprints) queda en el intent, medido con
el resto de R/J/JSON. Esto puede agotar antes la cota en historias grandes; no se
evacúa evidencia para admitir más IO. Retry restaura ese input sin repetir
before-model; timeout/deadlines siguen sujetos al Scope. Root1 conserva su lector
y migra a frame2 antes de nuevas mutaciones del runtime.

Cada retry Model consume una request nueva. Cada retry Tool reserva un sub-batch
de una call contra todos los ancestros, identificado en `scope2.retry_batches`;
no vuelve a debitar el batch histórico. La Usage de cada intento contribuido tiene
identidad propia; una contribución anterior no observada permanece desconocida,
sin estimador ni coste cero inventado. `effect_attempts` cuenta intents de despacho
confirmados del host, no prueba ejecución externa. Activo gastado y expiry no se
reinician por aceptar riesgo. La fila sigue acotada por nodos/efectos/receipts/J/JSON.

La key se entrega en `RunContext.idempotency_key` (tools con contexto) y
`ModelRequestParameters.idempotency_key`. ReqLLM stock usa la opción pública
`req_http_options.headers` para `Idempotency-Key`, sólo en el perfil cualificado
Chat. TCP sintético prueba buffered/stream reales; otros perfiles y caracteres de
control rechazan preIO. No se afirma que el proveedor deduplique, especialmente si
el intento original no llevó key. No hay retry por lease ni fallback de transporte.

Resultados, consulta y eventos terminales exponen `historical_uncertainty` acotada.
El original no se convierte en succeeded/reconciled por éxito del nuevo intento.
Start/prune no pueden eliminar esa evidencia por accidente: requieren el ACK host
adicional `acknowledge_history/3`, ligado al hash del conjunto retenido y
`allow_evidence_deletion: true`. Reconoce permiso de eliminación futura, no la
resolución del efecto, y no borra por sí mismo. Se conserva la salvedad R4 de
deduplicación después de borrar evidencia.

**2026-11-21 — bindings en raíces Composition y Flow.** Un registro incierto de
cada tipo ofrecía un binding que su transición rechazaba. `get/2` devuelve
`:retryable_effects` vacío para esas raíces y conserva los intents y la evidencia.
Solo documentar el límite habría mantenido una acción inviable en la consulta que
usan los paneles de operaciones. La reconciliación y el reintento administrativo
de estas raíces requieren certificar la evidencia del subárbol antes de ampliar
las transiciones. La sonda ETS conserva un efecto y la misma revisión ante los
rechazos en ambas raíces, y permite reconciliar y reanudar un agente individual.

Alternativas descartadas: reutilizar receipt/lease para reejecutar, marcar el efecto
original como exitoso, reconstruir input con hooks o cambiar su payload bajo la
misma key. Impacto major: campos aditivos en parámetros/contexto/resultados/query y
nuevas operaciones administrativas; callbacks ordinarios conservan key nil.
Migración y alcance están en la guía. Evidencia owner: Model2, retry/HTTP9,
compileforce91 y **suite908/0/28 seed37556 exit0** en el checkpoint a371.

**Gates posteriores, sólo tests/fixtures/docs:** dos VMs reconstruyen árbol depth2
desde bytes, con11 entradas de journal una vez y precios10→43. Compuestos Server
stream/cola/eventos, Session/restart/turno único, deny/cancel/reset y native por nodo
con retry Ecto pasan. Dos Models hijos inciertos se reconcilian separadamente. Cota
J pública72268/J−1 antes de Model hijo; JSON+cleanup y1024receipts exactos, incluidos
crecimiento de autorización retry y before/after ACK de nuevas transiciones.
Compile92/suite921/0/28 y consumidores candidato mínimo6/runtime106/extensible30/
SQLoptin12 pasan;117 módulos por perfil proceden sólo del TAR. Son grafos copiados,
no resolución limpia/G5 ni SQL/G3 real. La matriz owner archivada separa evidencia,
rojos de fixtures y límites. Review integrada sigue bloqueada; no C7 aceptado.

### 8.35. Admisión de argumentos finales sobre ReqLLM stock (2026-09-27)

**Problema demostrado y autorización.** La API pública Model sobre TCP stock1.24
rechaza como `invalid_tool_arguments` un sobre final válido cuando el primer delta
contiene `""` o `{`, aunque los controles nombre-solo/JSON completo funcionan.
ReqLLM conserva `invalid_arguments`/`unparseable_arguments` del fragmento inicial;
su contrato público no demuestra que sean invalidez terminal normativa. La
aclaración contractual fechada en el archivo conserva evidencia e interpretación
corregida. El usuario autorizó adaptar la admisión sin fork ni upgrade; el
coordinador confirmó la política fail-closed de errores explícitos antes del cambio.

**Contrato host elegido.** Se consume una sola Response final materializada por
`process_stream/2`. Los dos flags son diagnósticos conservados, no un veto autónomo:
la admisión exige JSON final estricto, sobre obligatorio, JSV lógico y exterior,
terminal válido, identidad y autoridad existentes. Cualquier valor **no nil** en
`:error` **o** `"error"` de `ToolCall.metadata/1` rechaza `invalid_tool_arguments`,
incluyendo `args_lost`, `missing_fragments`, errores desconocidos, `false` y `""`.
Las dos claves se comprueban independientemente; nil en una no oculta la otra.
Es política ExAgent, no una atribución de intención normativa a ReqLLM. El accessor
stock devuelve mapa y normaliza metadata de otra forma a `%{}`: no prometemos
recuperar una forma perdida por ese accessor ni inspeccionamos campos privados.
Metadata adicional debe seguir siendo JSON portable; el rechazo existente de datos
no portables permanece. No se borran diagnósticos para maquillar historia o trazas.

**Beneficio/alternativas.** Fragmentación normal deja de decidir arbitrariamente
la ejecutabilidad de la misma llamada lógica. Validar sólo el mapa final o usar
`ToolCall.resolve` con schema raw no detecta fallback con pérdida: JSON completo
seguido de whitespace o basura puede conservar un mapa válido con `args_lost`.
Rechazar sólo ese tuple permitiría errores explícitos desconocidos portables; se
elige fail-closed sin otro modo configurable. No necesitamos resolver dos veces,
ejecutar callbacks stock, reconstruir wire ni añadir otro materializador.

**Impacto/migración.** Cambio de admisión de la major en preparación: una llamada
final válida con flags históricos puede ejecutarse; pérdida explícita ahora devuelve
`invalid_tool_arguments` de forma directa en vez del rechazo incidental de metadata
tuple no portable. Consumidores no deben usar esos flags como oráculo de resultado
final. Codec2/envelope1, args lógicos, Ecto, hooks/permisos efectivos, C7/CAS/Scope,
límites J/JSON/retención y cleanup permanecen. No se migran snapshots ni se repiten
efectos; nominal1.3.0 y lock stock1.24 se conservan.

**Verificación requerida.** Rojo público previo y verde con mismas identidades;
positivos nombre/vacío/prefijo/completo/buffered, historia exactamente un sobre,
efectos contados, Ecto y aprobación/reanudación; negativos JSON/schema/pérdida,
errores explícitos/alias, terminal/IDs/autoridad y cleanup. Review fresca y G2 live
recalifican esta admisión por separado; la suite offline no acepta proveedores.

### 8.36. Explicit non-reasoning execution and persisted Model binding (2026-09-27)

**Approved before implementation; scoped offlineb609 accepted after fresh review.** The
public stock1.24 option experiment (16 attempts/9 TCP/7 pre-IO failures) demonstrates
that truthful reasoning-capable OpenAIChat models can request `reasoning_effort:none`
without a new provider or parser. Canonical max_tokens triggers a stock rewrite
warning rejected by on_unsupported:error; the public max_completion_tokens provider
option avoids that warning. Luna motivates the case; no model ID is hardcoded.
Mandatory-reasoning models and targets without explicit none support stay excluded.

**Instance contract.** `reasoning_mode: nil | :none` is explicit; nil preserves
existing behavior. None requires the existing qualified OpenAIChat/tools profile,
truthful reasoning.enabled=true, effort.supported=true with `"none"` among values,
and thinking.disable_supported=true. Trusted hosts project current catalog evidence
into these capabilities; optional reasoning alone is insufficient, and mandatory
reasoning must never be projected as disable-supported. Effective supports_thinking
is false. Exposed reasoning content/details remain rejected, including native+tools.

For none, ModelSettings.max_tokens remains the only output-limit authority:
1..4096, default4096, mapped internally to public provider_options.max_completion_tokens.
The canonical key is omitted; no arbitrary provider options, raw overrides, hidden
retry or on_unsupported downgrade. Temperature must be nil; explicit values reject,
not disappear. Invalid mode, incompatible profile/capabilities and settings fail
pre-IO. Ordinary nil-mode defaults are unchanged.

**History and persisted binding.** None responses write message continuation v3,
with top-level reasoning_mode="none" and unchanged envelope1. Readers1/2 remain;
none never adopts older response history by inference, and changing mode/target or
current capabilities rejects before IO/effects. A response marker alone cannot bind
an uncertain first request without history. Therefore an optional generic no-IO
`Model.continuation_binding/1` returns `{:ok, portable_json}` or an error; absent
callbacks default to `{:ok,nil}`. Values are limited to4096 JSON bytes after normalizing
keys; exceptions/invalid values become invalid_model_continuation_binding and overflow
model_continuation_binding_too_large. No full value/config is placed in errors/events.

The ReqLLM Chat tool bindings record the provider, model, profiles and effective
base URL. The `:none` and OpenRouter bindings also record relevant capabilities
and OpenRouter includes routing policy. Both Chat tool profiles use ReqLLM's
public URL resolver for the binding and the HTTP request. Unprofiled nil-mode
models keep the nil binding.
Bindings exclude credentials and counters. Frame restore checks the binding
against the current trusted template before app-codec load and against
its returned model afterwards: a codec cannot hide a changed target/mode/capability.
All nodes, approve/resume, reconciliation/retry and pre-first-response uncertainty
use existing restore/admission boundaries; no independent execution engine is added.

The first Chat POST can become uncertain before there is a response to identify
its producer. A retry with the same key reached a second local server after an
instance or provider default URL change under the same host reference and codec.
Binding the destination before IO covers that gap and propagates through Fallback's
ordered child bindings. Storing a separate target on the model intent would add a
persistence contract and cover only that retry path. Pending Chat records without
a binding or with a nil endpoint in an older binding need their original release
and configuration, including approvals whose tool has yet to run. Existing
response metadata retains the instance or model URL. The static binding is where
implicit destination changes are checked.

The binding checks configured URLs at restore and assumes stable provider
configuration during the run. DNS, proxies, custom transports, credentials,
and provider-side deduplication are outside that check. Temporal's idempotency
guidance also relies on the external service to interpret a retry key. Jido AI
restores an interrupted stream with a terminal interruption and a new request
starts a new stream. [Temporal Activity idempotency](https://docs.temporal.io/activity-definition#idempotency) ·
[Jido AI interrupted streams](https://jido-ai.hexdocs.pm/request_lifecycle_and_concurrency.html#restoring-an-interrupted-streamed-request)

**Versioning and budgets.** New captures use Frame3, each node containing model_binding;
root frames retain children and Scope2, child frames retain their local Scope1 data.
Legacy root1/tree2 is readable only when the current binding is nil; a binding-aware
model rejects missing legacy evidence as continuation_model_binding_changed.
Abort2 similarly adds binding to the non-executable abort frame; abort1 reads only
with current nil binding. Snapshot4, scope formats and envelope1 remain unchanged.
Binding bytes count in existing aggregate J/JSON and per-tree cleanup reservations;
4096B/+1 and exact aggregate boundaries need tests. Data-only retry_save replays its
original command exactly: it does not rewrite old frames or call Model/callbacks.

**Alternatives/migration.** A mandatory ReqLLM-specific app codec would couple Frame
to a provider and could be bypassed by a codec reconstructing a changed template;
an optional generic binding callback is smaller and reusable. Hiding mode in generic
metadata or downcasting versions would let old readers silently discard the new
contract. Old readers must reject Frame3/Abort2/continuation3; existing nil-bound
legacy data is read deliberately, never used to infer a none execution. Consumers
enabling none need current capability evidence, absent temperature and updated
readers; apps still own codecs/refs/auth and side-effect reconciliation.

**Required evidence.** Public stock TCP/settings/tool/Ecto/native/history plus
zero-effect capability/reasoning/terminal/loss negatives; persisted approval and
first-request-uncertain mode/endpoint/target changes with an empty app codec;
matching positives, legacy custom/root1/tree2, child bindings, abort/reset and
binding/aggregate budget/retry-save boundaries. New freeze, fresh review and live
G2 are separate from accepted admission2a74/TAR3c180 and cannot reuse their verdicts.

### 8.37. Public incomplete terminal takes precedence over projection failure (2026-09-27)

**Scoped offline acceptance:** independent review/coordinator accepted source dda4
with focal55, independent16 TCP and native guards; portable qualification tooling
is a separately reviewed scope. No live Luna terminal is inferred by this receipt.

**Causal evidence/approval.** A six-request stock TCP comparison exposes finish
length and normalized usage with truncated tool arguments/args_lost, while ExAgent
classified only invalid_tool_arguments and lost the terminal classification. A
valid-arguments length control already returned incomplete_response:length and a
validated partial; tool_calls+truncated must still reject invalid_tool_arguments.
This reproduces a host error-priority problem, not proof about every live response.
The Luna live length-stream case remains unqualified: a separately authorized stock
diagnostic returned tool_calls and cannot establish the original response's finish.

**Narrow approved contract.** Any public final finish other than stop/tool_calls
has primary reason `{:incomplete_response, finish}`. The adapter attempts its
existing complete translation once under all schema/metadata/identity/profile guards:
on success, retain the existing validated partial response and qualified usage;
on failure, partial_response is nil, as already allowed. Never infer length from an
argument error, canonicalize invalid calls, strip flags, fabricate usage or introduce
an accounting-only response/new omission marker. Successful finishes use unchanged
normal admission. One public stock materialization and zero incomplete effects remain.

**Impact/migration/alternatives.** Consumers observing invalid_tool_arguments for a
genuinely incomplete terminal must now handle incomplete_response with possibly nil
partial. Usage remains unavailable from an unprojectable partial, rather than an
invented zero. Partial data has its existing error-data semantics; no new guarantee
of executable-history reuse is introduced. A new semantic omission codec or general
error framework was rejected as unnecessary to correct priority. No codec/schema/
snapshot/budget change. Tests preserve exact length-valid/truncated, tool_calls-
truncated, filter/unknown, effect counts, single terminal and cleanup; new delta
review is required and an old live red is not relabeled green by synthetic evidence.

### 8.38. R6: composición host durable sin modelo raíz (2026-09-27)

**Aceptación vigente (2026-09-29):** recuperación acotada `Composition.resume`
aceptada offline: ready9 empty/between/input sin operaciones propias y terminal
texto sin tool-history propia/typed-succeeded admitido; completed data-only.
Incluye fixes P1/P2 y guard post-ACK/observability descritos abajo. Owner FULL1733/
28excluidos/967.8s exit0, review fresca29(2+10+17)+113+3observability favorable y
padre identidad6/6 más mismos15probes/12.6s exit0, no15casos nuevos. Identidades y
recepción en [implementación R6](../development/r6-implementation.md).
Finito abandonado sigue agotado; ilimitado recuperable bajo límites vigentes.
Nuevas autoridades lógicas no capturan lease/budget; deadlines antiguos persistidos
no se amplían. Sin replay/repricing del prefijo, cambio de formato ni migración.
Contadores host exactos y uso normalizado/estimado mantienen distinta cualificación.
No batch/output-retry activo multileaf, raw/uncertain, C7 composiciones, delegación,
router/paralelo, R6 general ni SQL/live/producción; no preempción atómica de callbacks
iniciados. MCP SDK/R7/A9/G4 independientes. Los pendientes inferiores son históricos;
sus rojos P1/P2, harness y sampling10ms no se reinterpretan como pases.

**ACK de intent y dispatch (2026-09-29; aceptado en el subset anterior).** Dos probes
independientes retienen el ACK real de `begin_effect` hasta vencer presupuesto o
lease: el timeout calculado antes del journal permitía entrar en Model después
de expirar. La comprobación tras la respuesta llegaba demasiado tarde. El loop
revalida el Scope efectivo original∩actual∩intento después del ACK y de callbacks
de observabilidad, inmediatamente antes del dispatch buffered/stream. Reduce el
timeout al restante del mismo deadline; no vuelve a admitir ni renovar la reserva.
Un ACK confirma el intent, no concede autoridad temporal nueva. Si ya expiró,
RunError conserva el parcial y el intent durable sin outcome, refund o replay.

Beneficio: la espera de persistencia no amplía permiso de IO. Se descartan checks
sólo pre-ACK/postrespuesta y reiniciar el timeout. Bugfix del motor compartido,
sin API/formato/migración; consumidores siguen manejando `deadline_exceeded` y
recuperación explícita de incertidumbre. No promete preempción atómica de callbacks
ya iniciados. Regresiones cubren run/resume/stream, expiración budget/lease y timeout
restante positivo. Tools mantienen su timeout de tarea ya existente: expiración
con ACK retenido impide callable en los seis casos probados, y tres controles
positivos sí lo ejecutan; no se atribuye a tools un defecto no reproducido.
Evidencia, rojos conservados y gates finales en R6 implementation: FULL1733pases/
28excluidos/967.8s exit0, compile107WA/formato/diff0; aceptación aparte.

**Corrección de review P1/P2 (2026-09-28; hito previo a aceptación).** El review
reprodujo IO de A tras retener `on_writer`601ms con reserva600ms: restore calculaba
`now + reserved_ms`, mientras el descriptor normal usaba `Writer.started_at`.
Writer fija ahora un único deadline monotónico al ACK fresco, con el mismo origen
que elapsed/refund y la intersección lease/TTL/deadline persistidos. Activa y sucesores
usan ese valor; owner, codec/preparación y preflight revalidan al salir antes de
admitir la siguiente fase/IO. No se interrumpe ni revierte un callback ya iniciado.
ACK retenido sigue limitado por lease/TTL/autoridad; el presupuesto activo empieza
al recibir ese ACK, no se reinicia al preparar la hoja. CAS/fencing no sustituye
el control de presupuesto elapsed. Autoridades antiguas y budget abandonado intactos.

El segundo caso aceptaba claves root con valores inválidos y consumía el claim
antes de que Authority.intersect lanzase una excepción. Resume reutiliza antes de
CAS el validador estructural de Scope que run ya aplicaba: mismas razones
`invalid_usage_limits`/`invalid_execution_scope_options` en RunError, sin mutación.
También conserva `structural_scope_requires_model_aware_estimator` para estimador
de aridad1, sin invocarlo; la validación genérica no estructural permanece intacta.
No valida contenidos de permisos con reglas nuevas ni usa rescue/refund reparador.
Beneficio general: admisión temporal coherente y errores conocidos antes de adquirir
autoridad durable. Se descarta reconstruir la reserva, confiar sólo en lease o
compensar claims inválidos. Bugfix experimental, sin cambio de formato ni migración
de datos; consumidores deben manejar RunError y contabilizar preparación dentro
del presupuesto del intento. Rojo3/10→verde10/10 de probes intactos y regresiones
permanentes, incluido rojo→verde del estimador estructural; gates finales/limitaciones
en R6 implementation. Cierre worker2026-09-29: FULL1716pases/28excluidos/948.9s,
exit0, compile forzado107WA/formato/diff exit0 y fuente runtime/tests296/296
intacta tras FULL. Review fresca requerida; estos gates no son aceptación.

**Recuperación experimental implementada (2026-09-28; hito previo a review).**
`Composition.resume(definition, reference, opts \\ [])` continúa el mismo journal
con un claim/attempt nuevo y un único Writer/Scope. Referencia plana exacta con
version===1, id/record_id/revision/run_id y attempt_id opcional de correlación;
no token ni refresh silencioso. Opciones estrictas idénticas a run. El host debe
llamar recover administrativo explícitamente tras vencer el lease. Presupuesto
finito abandonado sigue agotado; no refund/reset ni ampliación de TTL/autoridad.

Problema demostrado: el ejecutor durable podía producir un prefijo confirmado pero
no continuar su sufijo. Se reutilizan loop, CAS y ScopeLedger exacto, frente a replay
global o un ledger paralelo. Empty/between/input confirmado, texto terminal seguro
sin tools propias y typed-succeeded actual admiten recuperación Frame9 multileaf.
Prefijos completed pueden contener tools/retries; no codecs, Model, callbacks ni
repricing históricos. El helper Scope instala atómicamente nodos cerrados no
estructurales, sin handles/monitores ejecutables; IDs/owner/raíz/árbol exactos.
Sólo raíz y activa aportan deadlines de admisión; un deadline histórico cerrado no
impide el sufijo. El lease/budget del intento se comprueba en Writer y no se captura
como deadline lógico raíz de nuevas ejecuciones. Autoridades antiguas conservan su
significado; no se reinterpretan filas previas para ampliar permisos.

Claim ACK precede callbacks/codec/mapping/IO. Input confirmado no se remapea; mapping
sin checkpoint puede repetirse y debe ser puro. Claim ACK perdido devuelve baseline
preclaim, token real y subtotal partial. Tras claim sólo ACKs recibidos, nunca lectura
Store para simular progreso. El deadline raíz actual participa en el CAS; un ACK
recibido tras vencer lease/TTL/deadline activo no autoriza callbacks nuevos, aunque
el claim confirmado sí forme parte del parcial. Completed es data-only sin claim/Scope/callbacks, incluso
con tiempos pasados mientras Store conserve la fila. Errores mantienen las fases
open/prepare/mapping/execute/checkpoint y output omitido no se presenta como éxito.
API aditiva experimental para major pendiente, sin formato/migración ni publicación.
C7/delegación/raw/uncertain/output-retry o batch activo multileaf siguen cerrados;
subsets singleton7/8/9 conservados. Evidencia nueva en R6 implementation, separada de
la aceptación previa de run; no aceptación automática de recovery ni R6 general.

Verificación owner final:33casos nuevos; FULL1706pases/28excluidos/933.0s exit0,
compile forzado107WA y formato. Incluye corrección temporal probada rojo→verde
con Store CAS/ACK retenidos. Requiere revisión independiente del delta integrado.

**Base aceptada (2026-09-28, anterior a resume):** `Composition.run/3` secuencial durable aceptado
offline con un único Scope/Writer/claim/presupuesto, mapping confirmado y refund
raíz sólo final. Inspección completed multileaf data-only; lifetimes7/8 y subsets
single-leaf9 conservados. Review favorable y probes padre recibidos; evidencia
exacta en [implementación R6](../development/r6-implementation.md). No restore
activo multileaf, C7 de composiciones, raw/uncertain, delegación, router/paralelo,
R6 general ni producción. Los hitos preparatorios inferiores conservan su fecha.

**Corrección causal Frame9 (2026-09-28, aceptada offline).** Dos reproducciones
independientes mostraron admisión de B confundida con mapping y pérdida del Writer
en un caller trap-exit escapando como excepción de acceso a mapas. El descriptor
conserva la razón acotada de Scope/cuota/deadline/capacidad; sólo fallos genuinos
del mapping/normalización/retención del input son `invalid_composition_input`.
Deadline previo y posterior al mapping informa `prepare`, sin adjuntar B.
La proyección distingue los errores de ambas lecturas Writer y de apertura:
`continuation_owner_lost` devuelve RunError con el último record efectivamente
recibido, token nil y usage partial. Si sólo falla pending, el record recibido
antes sigue siendo confirmado; si no hubo ninguno, el prefijo es desconocido/vacío.
No se consulta Store ni se reconstruyen tokens desde outputs vivos; tampoco se
cancela, reembolsa o repite IO. El caller sin trap-exit conserva la muerte enlazada.
Beneficio: diagnóstico operacional fiel y parciales verificables. Se descarta
rescue global y lectura Store-only porque ocultarían bugs o inventarían ACKs.
Impacto/migración: bugfix de API experimental para la major pendiente, manejar razones originales
de admisión en lugar de invalidinput; sin cambio de formato ni migración persistida.
Regresiones cubren quota/deadline vs mapping, razones grandes, pérdida en apertura,
mapping/Model B y ambas lecturas separadas. El probe original conserva su rojo4/5;
sólo una copia autorizada corrige la razón esperada. Review y padre verificaron
esa copia y dos probes terminales, sin ampliar la aceptación a R6 general.

**Frame9: API experimental aceptada offline (2026-09-28).** El seam interno
obligaba al host a poseer Scope/Writer y podía confundir un resultado vivo con un
checkpoint confirmado. `Composition.run(definition, input, opts)` añade la entrada
experimental durable, fail-fast, sin otro motor. `continuation` es obligatorio;
kind/composition/definition se derivan del host y las contradicciones rechazan.
`root_options`, `step_options` por ID, `observability` y `trace_context` son las
únicas opciones superiores. Duplicados, IDs/claves desconocidos e inyección de
scope/historia/identidades/frames/continuación interna rechazan antes de IO.

Un único Scope/Writer/claim recorre la definición mediante el loop existente.
El resultado y token se capturan antes del cleanup en `after`, también al fallar
create/claim. OTel existente recibe span raíz sin Model ficticio y hojas hijas;
el attempt se obtiene del claim confirmado (receipt al quedar released).
No se persisten contextos ni se suman métricas de generaciones como otro consumo.

Proyección común con inspección completed: raíz sin modelo ni historia viva,
steps ordenados con input/output/omisión/historia confirmados; contadores/usage
del ledger ancestral, sin sumar snapshots hoja. Accounting rechazado conserva
partial; fallos execute/checkpoint se proyectan conservadoramente como subtotal
partial, nunca como actividad completa. `RunError.partial` mantiene output raíz
nil, error_step_id/error_phase y estados not_started/running/completed confirmados.
El último output omitido es error público aunque el cursor durable sea completed.
Retención/token usan mecanismos existentes; retry del token sólo escribe Store.

Impacto/migración: API experimental aditiva para la major pendiente, configuración
Writer explícita; sin migración persistida ni nueva API resume. La inspección
interna completed devuelve ahora el mismo resultado ampliado. Se descarta un modo
efímero alternativo, sumar resultados vivos y cancelar/refund para fingir terminal.
Pruebas nuevas incluyen API texto/typed/tools, parciales y ACK, VM data-only,
tracing y owner kills. La matriz de capacidad añade límites públicos Writer±1,
JSON completo+cleanup±1 y token±1 sobre comandos de secuencia reales. Receipts
adicionales proceden de node_checkpoint CAS, no de mapas fabricados. OutputA
consume una reserva: el predecesor sobrelleno se rechaza antes del cierre, que
sigue cabiendo en el horizonte exacto. Cancel de intentB conserva incertidumbre
y presupuesto sin refund; no inventa outcome para aparentar cierre. Metadatos
inertes acotan los probes de bytes; no son un nuevo productor/API de payload.
Gates y recepción independiente se detallan en implementación R6.

**Frame9: vertical durable aceptada offline (2026-09-28).** Nuevas
raíces usan9; lectores y escrituras de lifetimes7/8 conservan su versión. El mismo
Writer/Scope/Store ejecuta ahora A→B→C mediante el seam `run_composition_step/4`.
Descriptor/ticket ligan PID, revisión e índice; attach añade una hoja y consume el
ticket antes de CAS. Mapping recibe únicamente outputs portables confirmados por
step ID. Entre pasos conserva claim, lease y presupuesto; sólo la última hoja
reembolsa desde el claim raíz y libera ejecución. Record exige terminalidad iff.
Frame/Transition preservan hojas completadas y ligan node_id a la hoja activa.
Productor, accounting partial y reservas reconocen9 explícitamente; las reservas
de nuevas hojas incluyen el prefijo retenido sin reescribir snapshots completados.

Restore activo N>1 rechaza por cardinalidad del binding antes de claim/callbacks;
completed multi es data-only validado con binding/policy host exactos. Ask y
delegación estructural permanecen fail-closed. No hay opción pública de versión,
relabel de fixtures ni migración de datos. Beneficio: ejecución durable secuencial
sin motor/ledger alternativo ni outputs vivos como autoridad. La API/proyección/tracing
se integran arriba; la aceptación incluye revisión y probes padre, no sólo focales.
Evidencia, matriz y límites en implementación R6; R6 general sigue abierto.

**Histórico Frame9: hito preparatorio de validación (2026-09-28).**
El singleton actual no representa prefijos A→B→C; además, comprobar toda la
evidencia output/tool contra cada hoja rechaza evidencia válida de sus hermanas.
El contrato aprobado conserva las claves raíz8 en9 y añade el cursor
`between_steps`: children es el prefijo exacto del binding, con índices enteros,
refs/enlaces exactos, anteriores completed y una última hoja running o completed.
Una omisión permite cerrar la hoja pero bloquea sucesora; nil portable es válido.
La validación Frame9 es explícita, sin degradar el frame completo a singleton7/5.
Scope/authority cubren exactamente raíz y hojas; la raíz no tiene IO propio.

Este hito implementa sólo esa validación estructural y particiona evidencia por
hoja conservando cobertura global de modelos/tools/output, requests host únicos
y call IDs de proveedor reutilizables. Filtrar sin cobertura global perdería
huérfanos; duplicar el motor o inferir outputs vivos contradice la continuación
confirmada. Los tests de estructura no sustituyen Record/evidencia/transiciones.
El productor sigue en8 y Record/Writer todavía no admiten lifetimes9: no es una
opción de ejecución ni una migración habilitada. La integración pendiente debe
conservar lifetimes7/8, reservas, autoridad, refund raíz único y ACK antes de IO.
Sin bump/publicación ni nueva API; aceptación del secuenciador pendiente.
Evidencia owner:31 pruebas nuevas y focal523 WA48seed37556, exit0, detalladas en
implementación R6. El grafo de evidencia compuesto en tests usa hojas reales
independientes; **no demuestra A→B→C bajo un Writer** ni restore multileaf.

**Restore Frame8 final/control (2026-09-28, aceptado offline acotado).** Dos
fixtures Writer8 auténticas reproducen `unsupported_composition_boundary` para
prefijo consumido→texto y batch actual resuelto. El consumidor selecciona primero
cursor/request actual; una atestación histórica no elige la rama actual. Sólo una
hoja, sin approvals, planes, incertidumbre ni delegación. Todos los batches deben
tener observaciones aceptadas y control final; los prefijos deben ser continuables.
El batch actual consume returns confirmados ordenados, con el reductor existente
desde el contador anterior y contraste del postcontador persistido. Rehidrata
tool_calls del prefijo y suma el batch actual una vez. Fatal portable (incluido
agotamiento seguido de success) permanece fallo; no reconstruye excepciones BEAM.

Esto permite recuperar trabajo confirmado sin repetir permisos/hooks/callables,
settle, resolución ni contribuciones históricas. Scope2 sigue siendo fuente de
accounting cualificado, sin repricing. Nueva IO sí requiere autoridad original∩actual,
admisión/deadline vigentes y los seis contadores runtime-owned entre hooks. Menores
quotas no invalidan cierre/fatal histórico. Selección efímera protege fail ante
stubs contradictorios hasta append exitoso. No nuevo formato/API/migración: legacy7
con tools permanece bloqueado. Se descartan replay de batch y saved→false/nil por
perder control. Configuración host/fingerprint/Model.validate_resume siguen activos
también para fatal tipado: errores de preparación conservan evidencia y pueden
preceder su consumo. Matriz99casos y focal261pases, con comandos/identidad en
implementación R6. Ambos negativos obsoletos fueron actualizados con autorización;
el FULL posterior detectó una assertion ajena MCP sobre motivo DOWN. Bajo autorización
se corrigió sólo su oracle y se añadieron dos regresiones de orden; runtime intacto.
FULL owner final1568pases/28excluidos/716.8s exit0, separado de review50casos
distintos (43focales+3probes independientes+4adyacentes), sin P1/P2 reproducible.
Padre cotejó source12/12 y reejecutó los3probes intactos WA48seed37556, exit0/9.3s;
acepta sólo single-leaf Frame8 final/control y prefijos continuables. Informes y
hashes en [implementación R6](../development/r6-implementation.md). No nueva
transición terminal para un fatal restaurado. Raw, uncertain, no-control,
rejected/omitted, legacy7 con tools, approval/retry-plans, delegación/A→B y R6
general siguen fuera; no cualificación SQL/cloud/live.

**Productor Frame8 accounting/control (2026-09-28, aceptado offline).**
La unidad añade `tool_batches` a las nuevas raíces, con límites por
request, observaciones independientes del ledger anteriores a retención y control
postsettle. Raw, observación y Scope se confirman juntos antes del ACK; el control
posterior no ejecuta ni contribuye otra vez. Usage inválido/omitido/noportable debe
rechazarse antes de aplicar external, conservando diagnóstico durable y subtotal
aceptado con proyección inequívocamente partial. No se modifica Scope2 para ocultar
omisión. Message/Outcome1/RequestData1/Record2 conservan sus formas.
Beneficio: cerrar los gaps de evidencia sin inferir datos desde hashes que omiten
usage ni reconstruir control desde statuses. Legacy7 mantiene su versión durante
su lifetime; no migración/relabel ni modo público adicional. Nuevas raíces sin tools
conservan las fronteras aceptadas. El productor por sí solo no habilitó restore
con tools; la excepción final/control aceptada se delimita arriba.
La ficha exacta está en `../orchestration/2026-09-28-native-f19085/tasks/tool-evidence-producer.md`.
Preflight detectó una discrepancia de alcance: `CompositionRestore.boundary/1`
rechazaba toda versión distinta de7 antes de clasificar completed/input/response;
ese módulo no figuraba en la lista runtime autorizada al owner. Se pidió incluir
únicamente su discriminación7/8, preservando guards de tools/prefijos/batches.
Padre autorizó explícitamente ese seam7/8; bloqueo resuelto. Completed continúa
data-only, incluso con efectos históricos, sin convertirlos en permiso de ejecución.

Forma exacta: mapa digest([run_id,request_id])→batch
`{run_id,request_id,limits,observations,resolution}`. Limits nombre→
`{schema_hash,max_retries}` captura antes de tareas; observations effect_id→
`{origin,presence,usage,application}` distingue ausencia de observación, nil explícito,
Usage cualificado y omitted/rejected. Application es none, contributed con complete
e ancestors, o rejected con PortableError. Complete preserva el predicado histórico
de tokens enteros; no equivale a availability ni factura. El helper crea recibo desde
input antes de ledger, sin autoatestación por export. Scope2 conserva sólo subtotales
aceptados; la negativa de Frame8 impide proyectarlos como completos.

Resolution nula o `{calls,settle_error}`; calls ordenadas contienen únicamente
effect_id/result_hash/retry/error. El reductor aplica límites capturados, consume
errores retry permitidos y conserva primer fatal aunque success borre un contador.
PortableError exacto code/message/details/omitted, UTF8 message≤512bytes y JSON≤4096;
mensajes fijos no serializan excepciones/configuración. CAS de control no cambia
Scope/outcomes/historia/modelo; validación común exige finals y observaciones exactas.
Cambios de evidence rechazan también en otros comandos, no sólo tool_resolution.
Writer7 se retira al expirar los lifetimes existentes, sin modo público nuevo.
Review independiente95 casos (55productor+33contrato+7probes), padre7probes intactos,
WA48seed37556 exit0; source19/19 cotejado. FULL1409/28 sigue evidencia owner.
Matriz, rojos, reservas e identidad en implementación R6. Sólo productor/validator8:
no reinterpreta usage/retry legacy ni habilita restore tools, A→B o cierre R6.

**Contadores runtime-owned ante hooks Model (2026-09-28, aceptados offline).**
Review124focales+8probes, padre8probes intactos WA48 exit0;15/15hashes y delta cotejados.
Informe/identidad en roadmap§5; aceptación de productor, no legacy/restore/R6 completo.
El diagnóstico final-tools demuestra reset before y contaminación after de
tool_retries sobre runs reales; el siguiente callback recibe el valor alterado.
Se preservan exactamente tool_retries, output_retries_used, run_step, tool_calls,
max_steps y agent.output_retries después de CADA capability Model, antes del
siguiente callback, captura, admisión e IO. Escrituras ignoradas restaurando los
valores confirmados; sin API de override ni error nuevo. Beneficio general: hooks
observan el progreso real y no recargan límites del loop. Normalizar sólo al final
de retained_transform deja contaminada la cadena; congelar agent entero impediría
selecciones legítimas. Mantener overrides requeriría un contrato durable adicional
sin consumidor demostrado. Hooks siguen siendo host confiable, no sandbox.
Impacto incompatible para callbacks que escribían esos campos: major pendiente,
configurar límites al iniciar y retirar dichas escrituras. Modelo, settings, tools
seleccionadas (incluido max_retries), proyección y respuesta válidos siguen libres.
Mapas genéricos conservan su contrato, sin campos inventados ni reparación de
callbacks inválidos. No cambia formato/lector/guard: el legacy persistido sigue
ambiguo y esta protección del productor no prueba integridad CAS de retry/usage.
Verificación owner: cuatro rojos causales antes del fix; matriz44 y focal371 WA48
exit0, compile forzado101/formato0. before/after×seis campos, cadena módulo/struct,
retries/reset, agotamiento, persistencia real directa/composición y transformaciones/
errores. FULL1354pases/28excluidos WA48seed37556 exit0,482.0s; evidencia owner separada
de la review recibida. Detalle en implementación R6.

**Integridad histórica batch/usage (2026-09-28, batch aceptado offline; usage bloqueado).**
Review141focales+4probes, padre4probes intactos WA48 exit0 y manifiesto13/13 cotejado;
identidad en roadmap§5. No aceptación de usage/retry/restore ni R6 completo.
Decode y CAS reales de outcome Model/step_output aceptaban borrar/reducir batches
y sus counts, o contribuciones tool14/22→0/0 o2/2, conservando journal e historia.
Frame estructural liga batches a las calls de cada response consumida por
run/request; output_resolution y siblings virtuales no admiten batches.
Beneficio: decode y todas las transiciones comparten integridad referencial.
Alternativas descartadas: validación sólo en output_resolution, repricing o nuevo
formato; no resolverían el vínculo común preservando datos válidos. Impacto:
bytes estructurales inconsistentes antes tolerados rechazan invalid_step_evidence;
sin migración de datos válidos ni cambios Record1/agentes/raw/retry plans.
**Usage bloqueado:** la premisa del diagnóstico de que result_hash cubre usage es
incorrecta. ToolReturn.usage se excluye explícitamente de Message.to_json; Outcome
usa esa misma codificación y el decoder devuelve nil. Historial/request_data/hashes
no prueban nil/non-nil ni cantidad/procedencia individual; snapshot sólo agrega.
Comparar ledger contra sí mismo no permite detectar borrado coordinado. Se requiere
decidir evidencia persistida por contribución antes de anunciar ese chequeo; no se
introduce formato/token ni se adivina cantidad. No repricing ni obligación para nil.
tool_retries legacy no se deriva de statuses: hooks Model
podían transformarlo bajo el contrato anterior. Guards restore intactos.
Verificación: rojo batch original corregido; usage/retries permanecen rojos conocidos.
Regresiones CAS/decode/atomicidad, controles
nil/quality/múltiples requests y gates completos; review recibida según cabecera.

**Cadena Model confirmada con atestación actual
(2026-09-28, aceptada offline).** Review208focales+7probes, padre7probes intactos
WA48 exit0, manifiesto17/17 y delta cotejados; identidad en roadmap§5, owner FULL1287
separado. No cierre R6/SQL/live. El guard response1 impedía
restaurar cadenas de corrección output ya confirmadas aunque Frame y OutputResolution
validan historia, posición, contador y ledger multipaso. CompositionRestore selecciona la
atestación success/retry del request ACTUAL tras N respuestas Model confirmadas,
sin batches ni efectos tool previos. Retries anteriores y siblings atestados sólo
son historia; pueden incluir Retry sin call, no una atestación obligatoria por paso.
Reusar claim/autoridad/consumo/Writer existentes, sin revalidar argumentos históricos,
reiniciar contadores ni repricing. Configuración host retry compara sólo descriptor
actual; los históricos siguen ligados a sus propias requests. Success data-only.
Alternativas descartadas: habilitar response2/3 por separado, replay general o segundo
validador en el clasificador. Extensión interna aditiva sin formato/token/migración;
cotas generales existentes, sin límite N artificial. Texto multipaso sin atestación,
batches incluso finalizados, incertidumbre, pausa/delegación y A→B quedan fuera.
El rojo causal previo al runtime rechazó cinco fronteras reales con
`unsupported_composition_boundary`. La matriz owner134/0 cubre VM/CAS/ACK/múltiples
interrupciones, evidencia histórica y límites exactos; gates y criterios en
implementación R6. La aceptación tiene review propia, no se deriva de gates response1.
Record.validate sigue siendo el único validador de evidencia antes de clasificar:
todos los efectos deben ser Model confirmed/succeeded/state_available, operaciones
Model, sin batches/retry_batches/outcomes/tool_retries/approvals/plans. Se exige
historia ejecutable y última Response actual; el contador existente incluye Retry
sin call, no se infiere de N ni del número de atestaciones. CallID repetido en requests
distintos es legítimo. Success consume datos; retry conserva configuración host
postclaim/cache/fingerprint/Model y admisión nueva actual∩original. ACK sólo Store;
intent sin outcome sigue uncertain, outcome actual sin atestación sigue bloqueado.
Una atestación posterior confirmada sí es restaurable; completed sigue data-only.
El delta runtime es sólo CompositionRestore; Frame/Writer/OutputResolution/Scope/
Authority/Record y los consumidores ExAgent permanecen intactos. No migración.

**Primera atestación retry confirmada (2026-09-28, aceptada offline).**
Revisión fresca167focales+5probes, padre5probes intactos, WA48 exit0; hashes11/11
y delta cotejados. Evidencia e identidad en roadmap§5, sin cierre R6/SQL/live.
El rojo causal
rechazaba `unsupported_composition_boundary` con una atestación real recuperada.
Sólo response1 sin otros efectos, con evidencia exacta y autoridad original.
Se consume el Retry histórico sin
repetir su validación, pero una request NUEVA requiere configuración host ejecutable:
reflexión/changeset vacío después del claim, comparación exacta del descriptor y
fingerprint, bindings y admisión actual∩original. No módulos seleccionados por JSON
ni garantía de identidad semántica si código/schema conserva sus refs.
La configuración se prepara una vez por intento en estado efímero interno, no
opciones caller; callbacks puros pueden repetirse en otro intento. La reflexión
puede llamar changeset vacío, nunca args1. Se conservan Model.validate_resume y
bindings pre/postcodec. Agotamiento conserva output_retries_exhausted con diagnóstico
portable Retry.content, no errores Ecto reconstruidos. Partes/contador se confirman
junto al intent Model nuevo mediante el Writer existente, sin checkpoint/token/
formato intermedio. Repricing sólo de operaciones nuevas, nunca de historia.
ACK retry sigue siendo sólo persistencia; intent sin outcome conserva incertidumbre.
La protección fail contra stubs contradictorios se elimina tras append exitoso,
antes de respuestas futuras. No arrastra una selección histórica a response2.
En esta primera unidad, restore de request2/response2/retry2/success2 pendiente seguía rechazado (ampliación atestada arriba), aunque el loop
vivo pueda continuar y completed/token step_output sigan siendo data-only. No
promesa de recuperación general después de la segunda respuesta, A→B o R6 completo.
Alternativas descartadas: revalidar args históricos, ejecutar tools inertes como
configuración futura o crear un motor/checkpoint paralelo. Propuesta interna
aditiva de la major pendiente, sin migración/publicación. Runtime acotado a ExAgent
y CompositionRestore; Writer/Frame/Scope/Authority/Record intactos. Matriz permanente
en `composition_output_retry_restore_test.exs` y evidencia owner en
`/tmp/opencode/output-retry-20260928-f18f527a/REPORT.md`:58casos nuevos, focal297,
compile101 y FULL1211pases/28excluidos WA48 seed37556 exit0. Diseño aprobado en la ficha
`../orchestration/2026-09-28-native-f19085/tasks/output-retry.md` del checkout.

**Consumo output succeeded (2026-09-28, aceptado offline).**
Revisión independiente109focales+5probes, padre5probes intactos, exit0; hashes11/11
cotejados. Owner FULL1153/0/28 WA48/compile100/formato0 separado. Informe y límites
en roadmap§5; no cierre R6 ni cualificación SQL/live.
El guard anterior rechazaba incluso una salida Ecto ya validada y confirmada.
Revalidarla al restaurar repetiría tanto el changeset real como el changeset vacío
de reflexión llamado por output_config. Se añade únicamente Frame7 ready/response1,
una hoja running, un Model confirmed/succeeded/state_available y una operación,
con una atestación output1 succeeded portable del request actual. Record valida
primero posición, selección, descriptor/fingerprint y partes/hashes; la etiqueta
succeeded sola no concede autoridad. Sin tools ejecutadas/batches/retries/approvals.
Siblings de la misma respuesta se consumen en el orden exacto ya atestado, no se
ejecutan. Finish nil/stop/end_turn/tool_calls; no terminal fallido.

Binding host versionado (incluido output_ref) y perfil tipado/tool se validan sin
callbacks antes del claim. El descriptor persistido se convierte exactamente a
params descriptivos con tools inertes, sin resolver módulos desde JSON. Ambos
sitios de preparación evitan output_config para una selección efímera interna,
no una opción caller. Después del claim se conservan codecs, preparación de tools
host y Model.validate_resume/fingerprint; sólo el ganador reconstruye. No se
promete identidad del código/schema actual si el host no cambia sus referencias
versionadas, ni se introduce una API alternativa de descriptor host.

append_returns/succeed/Writer.finish consumen parts/result confirmados sin Ecto,
reflexión, Model request, after_model, mapping ni otra output_resolution. Se devuelve
el mapa JSON portable, no el struct vivo; el recorrido vivo conserva su tipo.
Omisión atestada devuelve composition_output_omitted antes del claim. Si sólo la
copia terminal excede capacidad, persisten marker medido y error de retención
existentes; completed no rescata otra copia. Un límite de historia menor que las
partes atestadas devuelve error con historia confirmada, sin inventar stubs
contradictorios ni desbordar otra vez al construir el error.

Alternativas rechazadas: reejecutar validadores, inferir módulos desde datos,
relajar guards para raw/retry/general o añadir un motor/token/formato. Extensión
interna aditiva de la major pendiente, sin migración, bump ni publicación. Scope,
floors, budget, deadlines y CAS no cambian; no repricing/doble suma. Matriz y gates
owner en implementación R6; aceptación independiente limitada a esta frontera,
sin A→B, SQL/live ni R6 completo.

**Slice textual aceptado offline2026-09-28:** reviewer169/0 WA48 con matriz final37,
padre37/0; owner FULL1125/0/28 separado. Identidad/evidencia en roadmap§5.
No atestaciones ejecutables, restore general, A→B ni SQL/live.
Problema demostrado: input0 no permite cerrar una
primera respuesta textual ya confirmada tras perder el owner. Se habilita sólo
Frame7 ready, una hoja response/run_step1, un Model confirmed/succeeded portable
y una operación Scope2, sin tools/retries/atestaciones. Perfil host text/tool y
fingerprint textual se comprueban data-only antes del claim y codecs. Se consume
la respuesta en prepare_run/handle_response/succeed, no por replay ni cierre nuevo.
Scope restaura precios y contribuciones una vez; no request ni repricing histórico.
Alternativas rechazadas: quitar el guard de efectos indiscriminadamente o añadir
otro motor/token/formato. Cambio interno aditivo, sin migración/publicación; legacy
y floors conservan sus contratos. Codecs/binding/registro son reconstrucción
permitida sólo para el ganador CAS, no garantía global de cero callbacks. Matriz
y evidencia en roadmap§5; atestaciones/A→B quedan fuera. La frontera exige historia
ejecutable input+response, texto no vacío y finish nil/stop/end_turn; no calls,
returns, Retry, batches, planes, outcomes ni approvals. Pruebas de VM nueva JSON,
ACKs, CAS, corrupción y límites cubren este slice, no restore general.
Los límites de admisión no vuelven a cobrar historia: request_limit1 consumido
permite cerrar sin request ficticio; tampoco se rechaza retrospectivamente una
contribución por estrechar el presupuesto de nuevos efectos. Deadline, reserva
activa y retención de consumo siguen comprobándose. Los estimadores actuales no
recalculan precios/uso histórico. Un codec no determinista no puede convertir
estado confirmado distinto en un cierre válido.

**Restore input0 aceptado offline (2026-09-28).** Review integral más corrección
del floor actual:171pases independientes; padre46pases, owner FULL1088/0/28 WA48.
Recepción e identidad en roadmap§5. Sólo input0 y completed data-only; no restore
general ni aceptación de las fronteras todavía rechazadas.
Frame5/6 conservaban contabilidad pero no la autoridad original: reconstruir desde
options actuales podía ampliar permisos/límites. Frame7 es el único nuevo writer
estructural (empty/running/completed), con autoridad efectiva capturada del Scope
raíz al create y de la hoja al step_input; el original es inmutable. Record2,
snapshot de identidad composition1, hoja Frame3 y ledger Scope2 no cambian.
Readers4–6 siguen; restore rechaza `composition_authority_missing`, sin migración
inferida. No se acepta un ledger como sustituto de permisos. Uso se intersecta
campo a campo (strict prevalece); políticas son conjunciones, no reglas concatenadas;
concurrencia usa mínimo. Deadline lógico UTC se separa de lease/budget del intento.

Seam interno `ExAgent.resume_composition_step(definition, reference, opts)`:
`:continuation` contiene Store/ID/referencias/lease y `:root_options` las restricciones
actuales de la raíz; las demás opciones son las actuales de la hoja. Reference liga
ID, record_id y revision. Preflight data-only valida binding, autoridad y retención.
Sólo ready, input confirmado request/run_step0, cero efectos/operaciones, una hoja
se ejecuta: claim CAS fresco antes de codec/registro y mismo loop/Writer/Scope.
No vuelve a mapear input. Claimed exige recuperación administrativa explícita tras
lease; abandonar una reserva no la devuelve ni recarga presupuesto. Completed sólo
devuelve `%{status: :completed, output: portable}`; omisión devuelve
`{:error, {:composition_output_omitted, marker}}`, sin claim ni callbacks.
Errores de preflight son tuplas; errores del loop conservan RunError. Otras fronteras
rechazan `composition_not_ready`/`unsupported_composition_boundary` antes de callbacks.
No empty, response, raw, atestación pendiente, aprobación, reconcile, A→B o delegados.
Alternativa descartada: ampliar resume agente/relajar Record2 o reejecutar history.
Es contrato interno de major pendiente, no publicación ni restore general. Los gates
y evidencia actual se registran en implementación R6: owner compile99/formato0,
focal123/0 y FULL1072/0/28 WA48 seed37556. Revisión fresca obligatoria.

**Recepción2026-09-28:** PASO ÚNICO aceptado offline tras revisión integrada y
fix de cardinalidad Frame6 en Record.tree_children. Review72/0 con siete probes
intactos; padre35/0, owner FULL1043/0/28 WA48. Reservas y límites exactos conservados.
Evidencia identificada en roadmap§5. No restore ejecutable, A→B, SQL/live ni R6
completo; los pendientes de review de los hitos inferiores son históricos.

**Unidad contractual de evidencia (2026-09-28, aceptada en el alcance anterior).** La revisión
posterior reprodujo dos regresiones: reserva de dos tools running con current
sintético incoherente, y output tipado confundido con dispatch. Un negativo nuevo
reproduce además Retry con call_id fabricado. No se relajan guards ni se conceden
excepciones por nombre/status: cada resolución de call tiene procedencia.

Se introduce Frame6 sólo para el contenedor estructural con `output_resolutions`;
Frame3 de hoja y Frame5 sin output siguen sin campos nuevos. Cada atestación
output_resolution_version1 liga run/request, descriptor portable (preimagen del
output_fingerprint de RequestData), primera output call y conjunto/orden exacto
de siblings, decisión succeeded/retry, bytes/hash de partes y resultado portable
o marcador de omisión. Se emite tras validación host, nunca por dispatch ficticio.
La transición `output_resolution` añade una entrada inmutable y conserva snapshot,
hoja y journal: ese intermedio explícito sólo permite la respuesta confirmada aún
sin sus returns. El siguiente request/finish exige los bytes atestados en historia;
decode no ejecuta Ecto, hooks o codecs. J/JSON/token acotan descriptor, partes y
resultado. Legacy Record1/Frame1–4 y Frame5 válidos sin output conservan lectores;
no se inventan atestaciones para datos viejos incompletos ni se borra historia.

La reserva continúa validando current y comando: sólo hermanos running pasan a
confirmed en la copia junto con sus outcomes; target permanece running sin su
resultado futuro hasta aplicar el payload. Ningún cambio llega al Scope/Store real.
Alternativas rechazadas: permitir returns sin journal por llamarse final_result,
tratar validation_error como pre-dispatch, omitir current_valid o copiar el frame
futuro completo. Descriptor output-tool limitado a65536 bytes JSON, comprobado con
params efectivos antes de admitir el request Model (el input puede estar ya
confirmado y no se borra). Native/text sin output tools no adquieren ese límite.
La atestación y sus partes/resultados cuentan en J/JSON/token/cleanup ordinarios;
no son una segunda reserva ni un segundo motor. El contador output_retries de
Frame6 coincide con Retry históricos, incluyendo Retry de texto sin call.

Si el resultado validado no es portable, la atestación conserva el marcador y el
cierre guarda esa misma omisión. Si cabe en la atestación pero duplicarlo al cerrar
excede J, el hijo puede omitir su copia: el marker se mide sobre el valor portable
atestiguado, conservado e inmutable. No es permiso de replay ni una salida inventada;
la API conserva el error de retención/omisión. Estas dos fronteras son comprobables
sin codecs. Es evolución interna explícita aún sin publicación; matriz y evidencia
owner en implementación R6; aceptación independiente acotada según cabecera.

**Corrección residual paso→hoja (2026-09-28, revisión pendiente).** Los probes
demostraron que emparejar call/return no prueba ejecución: una respuesta Model
confirmada permitía inventar un ToolReturn, y modificar un return histórico pasaba
decode. Frame5 ahora liga returns históricos y outcomes intermedios al journal por
nodo/request/call, schema/call hash, status y result hash, en ambas direcciones.
Un outcome confirmado requiere bytes correspondientes; un return requiere outcome
confirmado. Se conservan resultados pre-dispatch (denegados/no ejecutados), errores
y marcadores de retención verificables aunque no ejecutables. La reserva de capacidad
usa hashes de sus propios resultados sintéticos, sólo en su proyección de validación.
No basta validar finish: la misma evidencia rige CAS y Record.decode.

Un fallo de codec/capacidad después de join dejaba una hoja vacía huérfana. Writer
retira sólo esa adhesión antes de registrar el nodo o preparar el write; Scope exige
padre/token exactos, cero contadores/operaciones/retries y ningún descendiente.
No retira input confirmado, pending/dirty ni nodos con efectos; no hay rollback de
ledger, autoridad o contabilidad. Owner death conserva el mismo límite. Alternativa
descartada: resetear Scope o liberar sólo el ticket, que pierde evidencia o deja el
huérfano. Es corrección del formato interno no publicado: sin migración de datos
válidos, schema bump ni API run/resume; bytes falsificados antes tolerados rechazan.
Regresiones permanentes y evidencia owner en implementación R6; aceptación
independiente y expansión R6 siguen pendientes.

**Hito interno paso único (2026-09-28), no cierre secuencial.** Sobre la raíz vacía
aceptada y el fix de preflight del padre, <code>ExAgent.run_composition_step/4</code> (doc false)
admite exactamente una definición de un paso mediante un Writer estructural vivo.
No es Composition.run/resume ni un modo público de saltarse validadores. Writer
verifica binding host antes de mapping/codec/model, serializa un ticket host efímero,
confirma input y enlace con `step_input` y sólo después entrega al loop retenido
existente la hoja con Scope hijo. No inventa request/call del padre; Frame3, codec
Model y ServerSnapshot de la hoja se conservan. Autoridad/admisión son las del mismo
Scope ancestral y el root sigue con cero operaciones propias. Lease/deadline/budget
de raíz estrechan el deadline de la hoja; terminar usa el refund de Budget existente.

Frame4 tenía un contrato **exactamente vacío**, no campos opcionales de ejecución.
Se conserva su lector y su rechazo de hojas. Frame5 añade el contenedor ejecutado:
cursor running/completed y children con enlace exacto kind=step, step_id, index0 e
input confirmado. Referencias definition/policy/model/output coinciden con el binding
de la raíz. Sólo un paso/una hoja están habilitados; delegation y variantes futuras
se rechazan explícitamente, no se traducen a calls falsas. Record2/execution2 y el
snapshot raíz de identidad composition1 permanecen iguales: no bump cosmético de
su forma ni reinterpretación de Frame1–3. Frame5 habilita operaciones existentes
del loop más `step_input`/`step_output`, con validación de enlaces inmutables en cada
CAS y ledger↔journal en ambas direcciones, hashes de response/model y snapshots.

Output/cursor terminal se confirman tras la hoja; ACK perdido conserva el comando
data-only y no vuelve a ejecutar la hoja. Resultado no representable usa la omisión
explícita acotada del cierre de hijo existente; no permite replay. JSON/J, token y
reserva cleanup siguen activos; no se suma usage de snapshot sobre el ledger.
La alternativa de run_child efímero y Store por hoja se descarta porque no confirma
el input antes de IO ni conserva un único diario. La API interna es aditiva para la
major pendiente; ningún consumidor ni versión publicada cambia en esta unidad.

`Writer.step_status/3` valida y clasifica bytes como empty/input_confirmed/running/
completed contra configuración confiable, sin codec/mapping ni IO. **No reanuda**
una hoja interrumpida: Frame5 no se abre como Frame4 vacío. Falta persistir el piso
de autoridad/límites raíz y rehidratarlo junto con hojas antes de ofrecer ejecución
desde bytes en otro owner/VM. No usar el ledger como autoridad por omisión. Ese
pendiente, A→B y delegado ask/resume no quedan aceptados por el oráculo de paso único.
Evidencia propia y delta contra la raíz aceptada en el hito de implementación R6.

**Propuesta concreta previa a implementación; no aceptación runtime.** Primera
vertical: secuencia A→B, con delegado de B que pausa. Router y paralelo continúan
pendientes; este ADR no cierra R6. El detalle operativo y los gates están en
[implementación R6](../development/r6-implementation.md).

**Hito constructor implementado, separado del runtime:** `Composition.new/1`,
`binding/1` y `validate_binding/2` validan sin callbacks. Se emite exclusivamente
`composition_definition_version:1`, kind sequence, ID/version, pasos ordenados y
fingerprint SHA256 del JSON canónico existente. Cada paso liga definition/policy/
model_ref/output_ref e input_kind/input_version. Codecs y agentes sólo viven en la
definición host; model_ref versiona también el codec host. El límite es255 pasos,
referencias/IDs/versiones≤512 bytes UTF-8 y binding completo≤65536 bytes JSON.
No se han añadido run/resume ni frames ejecutables de hojas. Record2/Frame4 tienen
ahora el subset de apertura vacía descrito abajo; el protocolo secuencial restante
sigue siendo propuesta, sin bump de los writers legacy.

**Seam de Scope implementado (2026-09-28), no secuencia durable:**
`ExecutionScope.start_structural/2` crea una raíz host sin Model. El mismo ledger
admite hojas y agrega uso/restricciones ancestrales; la raíz rechaza admisión de
requests/tools/retries y contribuciones propias. El marcador es exclusivamente
estado confiable, no una opción pública de bypass ni autoridad recibida por JSON.
Scope2 permanece intacto: su restore verifica que ninguna operación pertenezca a
un nodo host estructural. Raíces agente legacy conservan operaciones propias.
Scope1 root-only no se usa como fallback estructural. El estimador raíz debe ser
nil o aridad2; uno aridad1 necesita una identidad Model inexistente y se rechaza.
Esto evita tanto el Model ficticio como duplicar el motor de contabilidad. API
interna aditiva de la major en preparación, sin migración de bytes legacy. Ocho
tests nuevos cubren loops hoja reales, carrera por presupuesto, precios/JSON y
rechazo atómico al importar operaciones raíz; suite971/0/28 WA seed37556. No es
evidencia del protocolo Writer/CAS/input/output/pausa de composición aún pendiente.

**Problema demostrado por inspección.** `ExAgent.run_child` no admite continuación
arbitraria. Frame3 identifica cada hijo mediante request/call/respuesta del padre;
Writer.config exige model_ref/model_codec y Writer.open captura un estado de agente.
Record.snapshot selecciona Server.Snapshot para toda fila de tipo agent. Una raíz
de composición no tiene ninguno de esos objetos: inventarlos falsearía journal,
historia y contabilidad. Tampoco basta encadenar dos runs durables independientes:
el cursor, el mapping y la autoridad ancestral quedarían fuera de su CAS común.

**Apertura estructural vacía implementada (2026-09-28).** Un rojo de Writer.config
sin model_ref/codec demuestra la frontera; Writer.open admite ahora configuración
interna kind:composition y definición host, con run_id/input/Scope estructural.
Valida configuración, binding, input y capacidad create+claim (incluyendo reserva
cleanup) antes del callback de registro del owner. Usa el mismo Writer,
Checkpoint, Transition, tabla/kind agent, CAS y receipts; no engine adicional.
Record2 contiene execution2 kind composition sin request_id/model_ref. Snapshot
composition1 contiene composition_id/run_id/binding/revision0, sin historia/Model.
Frame4 exige exactamente frame_version/kind/cursor/run_id/binding/input/scope:
kind sequence, cursor empty y Scope2 con sólo raíz y cero operaciones/batches.
Su binding coincide con snapshot, run_id y referencia definition. Datos persistidos
no reconstruyen autoridad ni callbacks: reclamar exige de nuevo definición host,
input idéntico y Scope estructural host vacío.

Se reservan y **rechazan**, no se simulan, children/step links, inputs mapeados,
outputs, approvals, efectos, cursor de hoja y terminación completed. Transition
sólo permite claim/recover/cancel/expire/delete después de create. Writer rechaza
operaciones de ejecución; ningún leaf loop puede entrar con este formato.
Los límites/autoridad del Scope host no se restauran desde esta primitiva; no hay
seam de hojas ni secuenciador. Record1/Frame1–3 siguen iguales y snapshot/restore
de agente rechazan Record2. Beneficio: persistencia y ownership reales sin Model
falso; alternativa descartada: Server.Snapshot ficticio o segundo Store/engine.
Contrato experimental aditivo para la major pendiente; sin migración automática,
bump ni publicación. Evidencia y límites en implementación R6; no cierra A8/C7
composición ni demuestra A→B.

**Decisión propuesta.** Composition es una definición host acotada, no un Model ni
un segundo motor de efectos. `new/1` valida una secuencia ordenada de pasos con ID
único, agente y referencias host versionadas. `run/3` recibe definición/input/opts;
`resume/2` recibe definición/opts con la misma configuración de continuación. Las
hojas entran en el loop existente mediante un seam interno; la raíz posee el mismo
Writer/CAS y Scope ancestral. No usa tools sintéticas para seleccionar pasos.

Resultado `{:ok, result}` con status completed/paused y `{:error, RunError}` con
progreso parcial siguen el contrato común. La raíz tiene model:nil y ninguna
historia propia; resultados/historias se consultan por step_id en orden declarado,
no concatenando conversaciones. Output terminal es el último output; parciales
mantienen explícitos los pasos confirmados. El ledger ancestral es la única fuente
del total: nunca sumar otra vez los subtotales presentes en esos resultados.

**Formato propuesto.** Record2 discrimina ejecución agent/composition; Record1 y
Frame1/2/3 conservan lectores y no reciben campos silenciosos. Composition usa un
snapshot de composición version1 sin modelo ni mensajes raíz y un Frame4 con
kind=sequence, definición ID/version/fingerprint, cursor, input inicial, inputs y
outputs confirmados, enlaces de pasos y Scope ancestral. Los nodos hoja conservan
sus datos Frame3. Un enlace step identifica padre/step_id/índice/input confirmado;
un enlace delegation conserva íntegramente el binding request/call existente.
La ausencia de model_ref sólo es válida en la ejecución composition discriminada.
No se traduce un árbol delegado legacy a secuencia por inferencia.

Definiciones, mapping y sus versiones proceden del host confiable. El fingerprint
canónico cubre orden, IDs, referencias de agentes/policy/modelo/output y versiones
de mapping; no hashes de funs ni resolución de módulos desde JSON. Cambiar código
sin cambiar la versión declarada viola el contrato host: el fingerprint no puede
demostrar identidad semántica de una función. ID/version/fingerprint se contrastan
antes de codecs, mapping, claim o IO de hojas. Autoridad actual se intersecta con
la original, nunca se recupera del payload como autoridad nueva.

**Fronteras de confirmación.** Confirmar output A antes de mapear B; confirmar el
input mapeado y su enlace antes de cualquier request B. ACK perdido mantiene el
comando exacto y sólo permite retry de persistencia. Resume no recalcula mapping
confirmado ni repite hojas terminadas. Un crash anterior al commit de un mapping
puro puede requerir recalcularlo: no se promete exactly-once para callbacks host
arbitrarios y el mapping no puede producir efectos externos. Pausa sólo se devuelve
tras ACK y quiescencia de todas las tareas propias; no se libera un owner dejando
un Writer separado activo. Incertidumbre de efectos conserva las reglas C7.

Grafo↔journal se valida en ambas direcciones: cada operación debe pertenecer a una
hoja existente y cada cursor/request/batch debe justificar sus operaciones; la raíz
estructural no tiene operaciones Model/Tool. Restore conserva contribuciones y
precios históricos por identidad, sin segundo débito/repricing. Inputs, outputs,
enlaces, resultados y tokens cuentan en J/JSON y en reservas cleanup antes de
admitir efectos; un resultado irrepresentable bloquea, no habilita replay.

**Alternativas e impacto.** Se descartan Model ficticio, tool orchestration falsa,
Store por paso y replay global. Un wrapper efímero sería desechable y no satisface
A8. La API es aditiva en la major en preparación; Record2/Frame4 exigen lectores
nuevos, sin bump/publicación ahora. Server/Session no ganan composición por aceptar
una fila agent: deben rechazar explícitamente un snapshot de composición. Su
integración queda fuera de esta vertical. Los lectores anteriores y sus fixtures
siguen siendo gates obligatorios; no migración automática de procesos vivos.

**Salida estable.** API pública A→B/delegado, restart de VM desde bytes, decisiones
host, dos resumers con barreras, autoridad/admisión compartida, ACK perdido, límites
exactos/+1 y corrupción bidireccional; suite offline warnings-as-errors y review
independiente. SQL A8/live son gates externos separados. El constructor/binding
tiene pruebas focales; ninguna garantía de ejecución/pausa/restart de composición
está implementada o verificada todavía.

### 8.39. OTel: pausa durable, identidad de intento y accounting (2026-09-28)

**Problema demostrado:** `{:ok, %{status: :paused}}` cerraba el span como succeeded;
faltaban attempt_id y referencia durable para distinguir pausa e intentos. Beneficio:
correlación de fronteras confirmadas sin persistir handles efímeros ni datos privados.

Paused cierra span y watcher existentes sin status OTel error. Resume conserva run_id
y record_id de lifetime, con nuevo attempt_id/span. `exagent.attempt_id` usa el bound
de labels existente. `exagent.continuation.{version,id,record_id,run_id,revision,attempt_id}`
proyecta sólo referencia pública validada por Event: mapa plano sin `__struct__`,
versión entera exactamente1; IDs UTF-8 del alfabeto permitido, máximo256bytes.
Referencia inválida se omite completa sin perder IDs válidos independientes del
resultado. Version/revision son enteros. Actor/token/record/payload/extras no se
recorren ni exportan. No se promete admitir cualquier término como resultado/usage.

Alternativas descartadas: succeeded oculta pausa, error inventa fallo, exportar el
record amplía datos privados y reabrir spans persistidos contradice handles efímeros.
No se inventan spans administrativos approve/deny/recover: requieren productor propio.
Sin métricas nuevas: request_count/tool_calls son admisiones host acumuladas lifetime,
no efectos ni deltas por intento (pausa1/1 con cero efectos; resume2/1 con un efecto).
No sumar snapshots entre intentos ni run totals con generaciones/hijos. Quality/source/
availability y coste estimado en cents permanecen: cero normalizado disponible con
provider_presence unknown; cache exclusive incompleta no inventa total inclusive,
subtotal parcial no es total.

Impacto/migración para major pendiente, sin bump: dashboards deben reconocer paused
como terminal del intento, no completion durable, y correlacionar run_id/attempt_id/
continuation.record_id. Sin migración persistida ni cambios Event/C7/accounting.
Verificación privada aceptada: owner145focales; reviewer145+9oráculos, padre9 intactos.
El P2 previo (struct Access y versión1.0) conserva rojo7/9 y verde9/9 en fix-validation;
14regresiones permanentes en los dos archivos nuevos. Integración ROOT y gates se
registran en roadmap, separados de esa aceptación privada. No cierre R7/G4, transporte
OTLP/backend ni SQL/cloud; Langfuse sólo referencia provisional, no elección final.

### 8.40. MCP Streamable HTTP: transporte opt-in y autoridad host (2026-09-28)

**Problema demostrado:** Client sólo ofrecía stdio; un servidor remoto no podía
usar la misma frontera Tool. La preflight también demostró que métricas públicas
de Finch no certifican HTTP1-only y que closures con distintos endpoint/principal
pueden compartir fingerprint de continuación. Ninguno se convierte en garantía.

**Decisión y beneficio general:** añadir `transport: :streamable_http` con URL y
Finch app-owned, usando APIs públicas stock Finch0.22. La app debe configurar pools
HTTP1-only y capacidad para requests concurrentes y control; no se detecta HTTP2 de
forma confiable. Se conserva Client como owner de admisión, IDs, deadlines absolutos,
generaciones y replies; workers/guardians acotan IO y cleanup fuera del GenServer.
Alternativa descartada: un adapter que materializa SSE antes de los límites host.
No se añade pipeline Req con redirects/retries ni se modifica ReqLLM.

MCP2025-06-18, handshake confirmado antes de ready, sesión acotada, JSONRPC IDs
exactos y JSON/SSE incremental terminal-aware. El primer terminal detiene parsing
y control: sufijos no invalidan resultados, independientemente de la segmentación.
Framing/errores/límites preterminales siguen rechazando. Retención host postdelivery
acotada, no hard RAM upstream/predecode. Timeout/desconexión dejan efecto incierto;
sin replay automático. Session404 invalida pending/generación; `reconnect/1` hace
handshake nuevo explícito. Close intenta DELETE acotado y para incluso con error.

**Expiración concurrente confirmada por HTTP (2026-11-21).** La sonda con ETS
registró un efecto remoto como `:failed` cuando el 404 era de otro POST,
incluido el POST que responde a un ping dentro de SSE. Solo la petición cuyo
404 se observa conserva `:session_expired`. El primario de SSE y las demás
peticiones abandonadas reciben `:session_invalidated`, que se registra como
`:unknown` en herramientas descubiertas. La generación anterior descarta
respuestas tardías, incluso un segundo 404. Marcar todos los 404 como inciertos
perdería el diagnóstico del rechazo directo. Los consumidores HTTP deben
manejar ambas causas y reconciliar los efectos inciertos antes de repetirlos.
[Gestión de sesiones MCP](https://modelcontextprotocol.io/specification/2025-06-18/basic/transports#session-management)

**Respuesta sin confirmar tras un HTTP 200 (2026-11-21).** Un rechazo del POST
de control, un cuerpo ilegible o la pérdida del socket dejaban como fallido un
efecto ya ejecutado. El acumulador que devuelve Finch permite distinguir estas
rutas de un rechazo del POST propio. Solo la herramienta descubierta convierte
el marcador interno en `:unknown` y conserva la causa original. Un error
JSON-RPC con el ID propio conserva su significado como respuesta remota.
Inferir la fase desde `:forbidden` u otros átomos confundiría el fallo de
control con el rechazo de la llamada. Las APIs directas conservan sus errores.

**Otros estados HTTP de la clase 2xx (2026-11-21).** Un servidor que
había registrado un efecto devolvía 202 o 204 y la continuación lo
marcaba como fallo confirmado. La clase 2xx indica que el servidor aceptó
la petición. Guardar el status observado permite conservar la incertidumbre
si falta la respuesta JSON-RPC. El perfil de ExAgent procesa cuerpos de
peticiones con status 200. El 202 sirve como acuse para notificaciones y
respuestas del cliente, también en el SDK Python. La API directa entrega
`{:http_status, status}` al host para que pueda reconciliar el efecto.
[Semántica de 2xx en HTTP](https://www.rfc-editor.org/rfc/rfc9110.html#section-15.3)
[Transporte MCP](https://modelcontextprotocol.io/specification/2025-06-18/basic/transports#sending-messages-to-the-server)
[Cliente del SDK Python](https://github.com/modelcontextprotocol/python-sdk/blob/v1.27.0/src/mcp/client/streamable_http.py#L304-L335)

**Respuestas HTTP informativas (2026-11-21).** Con Finch y Mint en HTTP/1.1,
un 100 seguido de 103 y un 200 válido dejaba como fallido un efecto registrado.
ExAgent continúa hasta el status final y aplica allí las reglas de sesión y
tipo de contenido. Interpretar las cabeceras interinas como finales permitiría
usar una sesión provisional o rechazar el resultado por su tipo de contenido.
El presupuesto acumula sus nombres y valores y carga tres bytes por status,
lo que acota también los bloques sin cabeceras. El SDK Python consume el
status final que entrega HTTPX. Jido recomienda ExMCP para el protocolo y
Jido Connect para gestionar conexiones. El perfil de ExAgent conserva el
rechazo de 101 y su límite a HTTP/1.1. Una conexión cerrada antes del status
final sigue devolviendo el error de transporte.
[RFC 9110 §15.2](https://www.rfc-editor.org/rfc/rfc9110.html#section-15.2)
[Eventos de Mint](https://github.com/elixir-mint/mint/blob/v1.11.0/lib/mint/http.ex#L826-L840)
[Cliente del SDK Python](https://github.com/modelcontextprotocol/python-sdk/blob/v1.27.0/src/mcp/client/streamable_http.py#L304-L335)
[Paquetes de MCP en Jido](https://hex.pm/packages/jido_mcp/2.0.0/files/README.md)

**Caída del proceso de petición HTTP (2026-11-21).** El servidor registró
el POST y envió HTTP 200. El cliente contestó un ping SSE antes de que se
detuviera el proceso local. El registro durable decía `:failed`. El monitor entrega
`:http_worker_down` sin el acumulador de Finch. La herramienta descubierta
registra `:unknown` porque el POST pudo ejecutarse. Exigir evidencia de
HTTP 200 dejaría abierta la pérdida de respuesta entre el envío y el status.
El cliente directo entrega el motivo al host para que pueda reconciliar el
resultado. Temporal describe la misma ventana entre el efecto y su
confirmación. Jido Connect asigna la persistencia de auditoría al host.
[Confirmación de actividades en Temporal](https://docs.temporal.io/activity-definition#idempotency) [Responsabilidades del host en Jido Connect](https://github.com/agentjido/jido_connect#host-responsibilities)

**Pérdida de respuesta antes del status HTTP final (2026-11-21).** En
loopback con ETS, un POST completo seguido de cierre del socket producía el
mismo fallo confirmado que una conexión rechazada antes del envío. Para
`tools/list` y `tools/call`, el callback de escritura de Finch marca en su
acumulador el intento de enviar el cuerpo. El transporte conserva el binario
JSON y su `Content-Length`. Una escritura fallida o un terminal ausente
después de ese punto dejan la herramienta descubierta en `:unknown`.
El marcador puede aparecer si se cierra una conexión reutilizada justo
después del checkout o si el peer solo recibe parte del cuerpo. Clasificar
por el error de socket mezclaría fases. Observar envíos con telemetría
requeriría un handler global. La API directa conserva su error original.
Los rechazos HTTP finales siguen usando su clasificación propia. Este
callback requiere HTTP/1.1 y usa una escritura adicional. Finch activa
`TCP_NODELAY` por defecto.
[Callback de Finch](https://hexdocs.pm/finch/0.24.0/Finch.html#stream_while/5)
[Envío con longitud explícita en Mint](https://github.com/elixir-mint/mint/blob/v1.11.0/lib/mint/http1.ex#L400-L415)

**Errores HTTP del servidor o del gateway (2026-11-21).** Un origen de
prueba registró un efecto y el cliente recibió un 5xx sin su resultado.
El SDK Python puede responder 500 tras entregar el POST a la aplicación.
El 502 y 504 describen una respuesta inválida o tardía del origen. Envoy
emplea también 503 si el origen corta la conexión antes de las cabeceras.
Cloudflare documenta respuestas inválidas con 520 y esperas agotadas tras
conectar con 524. En esos seis casos la herramienta descubierta registra
`:unknown` y el host conserva el código HTTP para reconciliar. Clasificar
todos los 5xx incluiría también rechazos como 501. La lista explícita
recoge las pérdidas de resultado documentadas. Durante una caída del
gateway habrá que reconciliar también algunas llamadas detenidas antes
del reenvío. El adaptador descarta el cuerpo de estos errores y reserva
el resultado JSON-RPC correlacionado para el perfil HTTP 200. Una clave
idempotente del servidor ayuda a resolver los reintentos de efectos.
[RFC 9110 §15.6](https://www.rfc-editor.org/rfc/rfc9110.html#section-15.6)
[Servidor del SDK Python](https://github.com/modelcontextprotocol/python-sdk/blob/v1.27.0/src/mcp/server/streamable_http.py#L484-L524)
[Respuesta de Envoy al reset](https://github.com/envoyproxy/envoy/blob/v1.38.0/source/common/router/router.cc#L1428-L1453)
[Error 520](https://developers.cloudflare.com/support/troubleshooting/http-status-codes/cloudflare-5xx-errors/error-520/)
[Error 524](https://developers.cloudflare.com/support/troubleshooting/http-status-codes/cloudflare-5xx-errors/error-524/)

**Pérdida del proceso Client durante una llamada MCP (2026-11-21).** El
servidor recibió el POST y la muerte del cliente dejó los argumentos en
el exit de `GenServer.call/3`. Una llamada directa propagaba el exit y una
herramienta durable guardaba el resultado incierto con el exit en
`RunError.reason`. El adaptador usa ahora el mismo resultado fijo que
`Server` y `Session`. Una ausencia cierta de un PID local se detecta antes
del envío, siguiendo el patrón de `Jobs`. Usar solo el motivo `:noproc`
clasificaría mal un cliente que muere con ese motivo después de enviar.
Un nombre registrado se resuelve en el `GenServer.call/3` y su salida
sigue siendo incierta. El proceso llamante recibe el resultado si puede
sobrevivir a la pérdida del enlace. ExMCP también distingue la caída del
transporte de la caída por un enlace ajeno al transporte.
[Llamadas de GenServer](https://hexdocs.pm/elixir/GenServer.html#call/3)
[Ciclo de vida de ExMCP](https://github.com/trust-arbor/arbor_mcp/blob/v1.8.1/CHANGELOG.md#L687-L696)

**Proyección de errores JSON-RPC de stdio (2026-11-21).** Un error válido
con el ID de la petición llevaba `message`, `data` y campos adicionales
al historial y al registro durable. La herramienta descubierta conserva
el código en `{:jsonrpc_error, code}`, como en HTTP. La llamada directa de
stdio ofrece el mapa para diagnóstico local. Proyectar en el decoder
quitaría datos que el host puede necesitar, como los campos de negociación
de versión documentados por ExMCP. La proyección se hace antes de construir
`RunError` y el historial. La retención se ocupa de las cotas de tamaño.
Esta frontera sigue la distinción de MCP entre error JSON-RPC y resultado
de ejecución con `isError: true`, y la separación que hace Jido Connect
entre errores de proveedor y datos públicos saneados.
[Errores de herramientas MCP](https://modelcontextprotocol.io/specification/2025-06-18/server/tools#error-handling)
[Diagnóstico de ExMCP](https://hex.pm/packages/ex_mcp/1.8.1/files/docs/TROUBLESHOOTING.md)
[Fronteras de Jido Connect](https://github.com/agentjido/jido_connect#architecture)

**Impacto y migración:** extensión opt-in para la major pendiente, stdio sin migración.
Consumidores HTTP deben supervisar/configurar su Finch HTTP1-only, dimensionar pools
y manejar errores explícitos, incertidumbre y posible error de close. Discovery
conserva schema para validación/autoridad Tool; paginación y contenido no textual
rechazan, sin pérdida silenciosa. `call_tool/3` directo es IO, no autorización.
Sin migración persistida ni cambio de versión nominal. Binding durable C7 de destino/
principal, OAuth, reconnect/replay SSE y otras versiones MCP no están cualificados.

**Verificación y salida:** privado aceptado121focales+6+2review/padre8; patch exacto
ffb311e8 integrado sobre ROOT Frame8+OTel previamente aceptado (review c58bcc93,
9+69 independientes; FULL1423/28 del integrador anterior). Gates nuevos y review
integrada MCP se registran en roadmap, sin confundir copias. La recepción posterior
acepta interop local con SDK oficial Python `mcp2.2.0`: stdio `2024-11-05` y HTTP
`2025-06-18`, JSON/SSE × session/stateless, tools textuales mediante Client/Tool y
permisos reales. Owner y reviewer ejecutaron los mismos cinco casos sin skips;
no son diez casos distintos ni un rerun padre. Procedencia/SDK sin parches y cleanup
verificados; cinco módulos MCP ROOT/copia byte-idénticos cotejados por el padre.
El harness sigue privado, pendiente de integración portable. Los límites65KiB/
pending4/tools4 son sólo HTTP; stdio usa defaults8MiB/128, sin prueba de estrés.
No cualifica OAuth/TLS, cancel/reconnect/chaos, C7 binding endpoint/principal,
protocolo2026, otros SDK, multileaf ni SQL. R7.4/A9/R7/G4 y R6 completos abiertos.
Informes y hashes de esta evidencia separada en el roadmap.
Opciones, errores, límites y propuesta histórica en
[implementación MCP](../development/r7-mcp-implementation.md).

### 8.41. C7 de secuencia: primer batch todo-pending (2026-09-29)

**Aceptado offline acotado2026-09-29.** Owner FULL1790/28excluidos/1121.2s exit0;
review independiente favorable271existentes+7propios, compile108WA/formato global/
diff0, identidad15+303; padre15hashes y helper/copia con roundtrip, mismos7probes
7pases/13.2s exit0. Los57casos owner son43+14, no reruns. Informes/SHA, log padre y
recepción causal de los dos antiguos negativos en [implementación R6](../development/r6-implementation.md).
No aceptación general R6, mixed/raw/delegación/router/paralelo, SQL/live/producción
ni binding MCP endpoint/principal. Siguiente unidad sólo investigación; históricos
y provenance intactos, recepción documental posterior a los bytes revisados.

**Problema demostrado:** una secuencia A→B→C podía confirmar A, pero el primer
batch de B con permisos ask fallaba antes de guardar approvals. Tool resolution
exigía outcomes finales inexistentes y Record2 no admitía pending/denied; eliminar
sólo el guard de pausa habría guardado un snapshot de hoja como raíz y omitido el
dispatch autenticado de `decide/4`.

**Decisión y beneficio:** extender explícitamente Record2/Frame9 con approvals
formato1 y estados pending/denied, usando el mismo Writer, reducer, Scope y APIs
`Continuation.get/decide` y `Composition.resume`. La pausa raíz conserva exactamente
runtime, snapshot estructural y efectos del checkpoint batch confirmado; agrega
bindings efectivos post-hook y devuelve el saldo del intento completo. B permanece
running en disco. El resultado proyecta paused, output nil, A completed/B paused/C
not_started, referencia de revisión ACK, intento confirmado, checkpoint/error nil.
El bucle se detiene antes de ejecutar C. Sin ACK, sólo parcial confirmado y token
real de Store, nunca pausa anticipada ni revisión inventada.

La certificación compartida en Frame exige primer batch propio, calls funcionales
únicas, reserva exacta, cobertura calls↔approvals, ausencia de efectos/observaciones/
contribuciones/resolución propia, retry-plan o control mixto. Writer sólo omite la
escritura de tool_resolution con todos los resultados pending y controles false/nil,
sin settle_error; revalida al pausar, incluyendo Scope exportado. No fabrica control
final. Las tareas de tools se admiten independientemente: un sibling allow **puede
efectuar IO** antes de descubrir mixed. Ese batch falla cerrado preservando efectos
e incertidumbre, sin pausa ni refund. No se promete barrera preadmisión global.

Cada approval se liga a tool/schema seleccionado, run/request/call y refs; args son
los efectivos, no se comparan con el original del modelo. Requested revision debe
ser old+1 y quedar respaldada por receipt pause de ese lifetime. La validación global
preserva filas legítimas con efectos aprobados parciales; no las confunde con una
frontera restaurable. Sólo `decide` cambia una decisión y conserva el resto: parcial
pending, último approve ready, deny terminal. Pending/denied resume rechaza antes de
claim/callbacks; denied se inspecciona con `Continuation.get`.

Restore approved certifica el batch sin efectos, restaura su reserva **local de
bytes** y utiliza la reserva durable existente, sin readmitir contadores. La proyección
de capacidad usa los argumentos aprobados. El motor revalida args/policy/model/schema
actuales; deny vigente prevalece y puede producir outcomes denied y continuar
texto/C sin ejecutar tools B: no equivale al deny administrativo terminal.
Approvals históricas quedan inmutables y permiten
sufijos seguros. Espera humana no consume active budget, pero TTL/deadline lógico
siguen vigentes; nuevo claim reserva sólo saldo y el cierre raíz devuelve una vez.
Claims finitos abandonados agotan saldo; deadlines persistidos antiguos no se amplían.

**Alternativas descartadas:** Frame10, ledger paralelo, snapshot de hoja en raíz,
child paused persistido y un modo duplicado de Approval. La compatibilidad del formato
experimental es direccional: lectores nuevos conservan7/8/9 anteriores; lectores viejos
rechazan las nuevas filas C7 Record2. Consumidores de la major pendiente deben manejar
paused y consultar/decidir explícitamente antes de resume; no hay migración automática,
bump ni publicación. No se habilita restore general mixed/raw/delegación.

**Uso host con las APIs existentes:**

1. `ExAgent.Coordination.Composition.run(definition, input, opts)` requiere definición
   confiable y configuración `:continuation` existente. Tras `{:ok, result}` con
   `result.status == :paused`, conservar `result.continuation`: referencia pública
   exacta con version/id/record_id/revision/run_id/attempt_id; no contiene approvals.
2. `ExAgent.Continuation.get(store, result.continuation.id)` devuelve
   `{:ok, %{status: status, record: record, ...}}`. Consultar
   `record["execution"]["progress"]["approvals"]` para IDs/payload_hash y
   `record["revision"]`.
3. `ExAgent.Continuation.decide(store, id, :approve, opts)` (o `:deny`) requiere
   `record_id`, `revision`, `operation_id`, `actor`, `authorize`, `approval_id` y
   `payload_hash`. El callback confiable `authorize.(actor, decision, target)` devuelve
   `{:ok, actor_id}`; el modelo no autoriza decisiones. Usar nueva revisión confirmada
   y operation_id para la segunda decisión; reintentar ACK perdido con exactamente
   las mismas opciones/operation_id. Las decisiones sólo persisten datos.
4. Consultar de nuevo; sólo ready permite
   `ExAgent.Coordination.Composition.resume(definition, reference, opts)`, con la
   referencia exacta actualizada a la revisión confirmada y configuración host
   confiable. Resume adquiere nuevo claim; pending/denied rechaza antes de callbacks.
   Denied se inspecciona con get, no mediante un resultado success de resume.
   Un token `Continuation.retry_checkpoint/2` sólo reintenta persistencia; no resume.

**Verificación/salida:** VM BEAM nueva A una vez, dos decisiones y B→C; matriz de
ACK/CAS, presupuesto, corrupción, límites públicos±1 y reserva JSON/receipts en
`sequence_approval_test.exs`. Gates e identidad en R6 implementation y REPORT del
worker; revisión independiente y aceptación acotada recibidas según cabecera.

Ampliación owner de matriz: el parser de token limita bytes Erlang antes de Store;
esa cota es distinta de canonical-command/JSON+cleanup del CAS. Tokens de prueba
rellenados hasta ±1 pueden llegar al Store y ser rechazados como comando inválido:
no prueban un commit sobredimensionado. Los tokens originales sí hacen commit/replay
sin ejecutar tools. Tras approvals, refs/policy incompatibles rechazan preclaim;
schema y binding Model actuales se comprueban en preparación postclaim y fallan sin
efectos nuevos, conservando approvals. Barreras de observabilidad en ambas tools
aprobadas y en el siguiente Model prueban expiración budget/lease sin nueva IO y
controles puntuales con cinco requests/tres tools, sin segunda reserva de batch.
Esta ampliación sólo añadió tests; por sí sola no aceptaba C7/R6. La recepción
posterior acepta únicamente el subset anterior. Callbacks ya iniciados no tienen
garantía de preempción; JSON+cleanup es capacidad separada del parser de tokens.

### 8.42. Evidencia resuelta de la hoja activa de secuencia (2026-09-29, aceptada offline acotada)

**Subset activo Frame9 aceptado offline; R6 general pendiente.** La última aceptación
sellada en `sequence-active-evidence.md` recibe esta unidad después de8.41. El rechazo
incondicional de tools propias/approvals históricas impedía recuperar B tras resolver
su batch, aunque los consumidores single-leaf ya podían consumir esa evidencia.

`CompositionRestore` ahora clasifica una vista privada por run activo: effects,
operations/batches/retry_batches, tool_batches, output_resolutions y approvals.
No construye un Frame/Record singleton ficticio. Record.validate global y ausencia
global de Retry.plans preceden la selección; calls/reduce_resolution reciben siempre
el Record original. Helpers reciben child explícito; wrappers legacy conservan la
exigencia de approvals vacías. La frontera allpending aprobada se reconoce primero.

Fuera de ella, cada approval propia debe estar aprobada y ligada por su digest
run/request/call a exactamente un batch propio, con llamada existente y resolución
completa. Todo el batch exige efectos canónicos tool confirmed/final, status distinto
de pending/unknown, result_hash concordante y accounting none/contributed sin omisión.
La validación global conserva binding/receipt/revision/args efectivos; current-deny
predispatch no añade igualdad ficticia de args dispatch. Las approvals describen
historia resuelta: no autorizan otra request aunque call ID y args sean iguales,
ni se eliminan para pasar guards. Current allow no supera original ask: se conserva
original∩current y la nueva request pasa por admisión normal.

Tools se clasifican antes que output. Se reducen requests propios ordenados desde
cero y se contrasta tool_retries; el batch actual queda fuera del conteo de prefijo.
Se devuelven los consumidores existentes de tool history/batch/output retry/success,
sin duplicar contadores. Fatal actual mantiene error operativo sin Model/C/refund
inventado; fatal histórico rechaza globalmente. Preparación typed host conserva
precedencia. Completed approvals no imponen requisitos a between/input ya admitidos.

**Beneficio/alternativas/migración:** recuperación útil A→B→C reutilizando el loop,
Writer y Scope existentes. Se descartan records falsos, filtros que oculten errores
globales, borrar approvals y formatos/ledgers nuevos. API y persistencia no cambian;
host sigue usando recover explícito y referencia exacta. No migración ni ampliación
de deadlines antiguos. El cambio es aditivo en la superficie experimental de la major
pendiente; no habilita mixed/raw/administrative retry plans/delegación.

**Evidencia histórica del checkpoint:**25 casos nuevos y dos negativos antiguos específicamente
autorizados ahora positivos. Recorrido con dos VMs reales, approvals públicas,
efectos históricos únicos, contadores6/3 y coste58 con estimadores nuevos sólo para
requests nuevos. Matriz restante, logs/identidad y estado de FULL/review en
[R6 implementation](../development/r6-implementation.md). Este checkpoint no cierra
la unidad completa ni R6.

Ampliación de matriz de la misma unidad:30 casos nuevos, runtime sin cambios frente
al checkpoint. Autoridad refs/policy preclaim frente a schema/Model binding postclaim,
args efectivos/current-deny consumidos, contribuciones tool cualificadas exactas,
observability Model/tool con expiración real y positivos, ownership/fencing y límites
activos JSON+cleanup/receipts/history/checkpoint/parser separados. La API conserva
el rechazo de retry administrativo estructural; no hay productor nuevo ni datos
fabricados. Excepción tool conserva dispatch unresolved, no outcome confirmado.
FULL integrado único1845pases/28excluidos/1410.3s exit0; compile109WA/formato/diff0,
306/306fuentes intactas. Recepción posterior: review favorable40existentes+4propios,
identidad9+306; padre9hashes/copia roundtrip y mismos4probes4pases/16.7s/exit0.
Owner55=25+30; no sumar reruns. Informes/SHA/log en R6 implementation. Owner54/55
rojo,4focales correctivos y FULL verde siguen separados. Review original3/4 por
oráculo allow sobre ask conserva su fallo; copia corregida4/4 sin source fix.

**Uso host vigente:** usar la misma `Composition.resume/3` con configuración actual
y referencia exacta tras recover administrativo explícito; conservar approvals y
evidencia persistidas, no recrearlas para autorizar nuevas calls. El consumidor
reanuda B y luego C sólo si corresponde; fatal actual retorna fallo operativo sin C
ni refund final, sujeto a la prioridad de preparación typed host. Contadores host
exactos y contribuciones históricas no se redebitan/reprecian; tokens/coste
normalizados o estimados mantienen su calidad, no se convierten en factura provider.
Sin migración de API/formato ni bump. Legacy7/8/single9 y C7 allpending permanecen.
ETS y ficheros entre VMs no certifican durabilidad SQL. Token parse inflado no prueba
commit CAS válido oversized; capacidades JSON+cleanup/receipts/history/checkpoint
separadas. Callbacks iniciados sin preempción atómica. Mixed/control parcial/raw/
uncertain, retry estructural administrativo, delegación, router/paralelo y R6 general
siguen fuera, igual que SQL/live/producción. Próximo trabajo: investigación sólo
lectura de delegación+C7 quiescente/mixed-control, no implementación activada.

### 8.43. MCP: binding de destino y principal para C7 (2026-10-01)

**Problema demostrado.** Dos `Client.tools` reales sobre HTTP, con idéntico
nombre/schema y distintos endpoints o principales host, producían la misma huella.
Una aprobación persistida podía terminar ejecutando el segundo endpoint. El
callable captura un PID/configuración que el descriptor anterior no representaba;
nombre/schema no demuestran la identidad del efecto remoto.

**Decisión y beneficio.** `Tool.execution_binding` es metadata privada del adapter,
separada de `Tool.definition/1`. MCP la construye desde referencias confiables
explícitas del host: `continuation_binding: %{endpoint: reference, principal:
reference}`, con cada referencia `%{"id" => id, "version" => version}` no secreta.
El descriptor exacto version1 liga adapter MCP, transporte, revisión y ambas
referencias. HTTP añade SHA256 de la URL pública efectiva canónica, discriminando
destinos aun si se reutiliza por error la referencia endpoint. Sólo normaliza host
sin distinción de mayúsculas, puerto por defecto y path vacío `/`; no hace DNS ni
equipara rutas distintas. HTTP bound rechaza userinfo/query/fragment antes del
handshake. Stdio usa la referencia host de endpoint para identificar semántica de
command/args/env y confirma que la revisión respondida coincide antes de initialized.

Las referencias no autentican al peer ni prueban que las credenciales pertenezcan
al principal. Es responsabilidad host asegurar esa asociación y versionar cambios
semánticos, especialmente command/args/env de stdio. No se infiere principal de
headers ni de hashes de credenciales. Credenciales, URL literal, command/args/env,
Finch, PID, referencias de proceso y session IDs quedan fuera del descriptor.
Rotar credenciales del mismo principal reconstruye Client/Tool con las mismas
referencias y mantiene la huella; cambiar principal, destino, transporte, revisión
o referencia cambia la huella y restore rechaza antes de nueva IO de modelo/tool.

**Alternativas.** Inspeccionar captures/PIDs no da identidad durable y expone datos
efímeros. Incluir secretos o sus hashes impide rotación y no autentica un principal.
Añadir datos a description/schema altera el contrato del modelo. Confiar sólo en
un endpoint ID no detecta reutilización accidental para otra URL. Duplicar approvals
crearía otro circuito de autoridad. Se conserva el mismo fingerprint canónico,
Store, decisión, claim y revalidación existentes; RequestData2 acepta el descriptor
privado opcional exacto y sigue validando su preimagen y digest.

**Impacto y migración.** Uso ordinario MCP sin binding permanece disponible.
Protocol/Client marcan ausencia de referencia `:unbound`; al seleccionar la tool
para ejecución persistida se rechaza `:tool_continuation_binding_required` antes
de Model/tool IO. El error puede producirse tras la creación/claim inicial de la
fila vacía, conforme al orden existente de selección; no prueba ausencia de Store
IO ni inventa un terminal. Binding explícito inválido falla startup con
`:invalid_mcp_continuation_binding`; stdio con revisión distinta falla
`:mcp_protocol_binding_mismatch`. Target/principal cambiado en restore conserva
`:continuation_tools_changed`. Host no debe borrar la metadata para eludir el gate.

Las huellas de tools locales con binding nil y los descriptors locales/legacy
conservan exactamente su preimagen anterior. Pausas MCP históricas sin binding
confiable no se amplían ni se reetiquetan silenciosamente: reconstruir el nuevo
binding cambia la huella, por lo que se necesita iniciar otra ejecución y obtener
su aprobación explícita. Para HTTP durable mover auth de query a headers y declarar
referencias estables; el HTTP ordinario conserva su soporte de query. Extensión para
la major v2 pendiente, sin bump ni publicación ni migración de filas existentes.

**Verificación acotada.** Reproducción roja real Client/tools más rechazo de retarget
persistido; focales de endpoints/principals, rotación, schema/autoridad, protocolo
stdio, metadata/digest corruptos, URI alias y huella local idéntica. Cinco VMs nuevas
producen pause/get/decide, rechazan target y principal distinto sin modificar bytes
aprobados, y reanudan una vez con credenciales rotadas, modelo2/tool1 y un efecto TCP.
El Store de fichero es un fixture de un escritor, no SQL/durabilidad distribuida.
La recepción privada no cualifica la candidata integrada ni C7 multileaf/cloud/
producción; requiere la única revisión de integración. Guía de consumo en
[binding MCP durable](../development/mcp-continuation-binding.md).

### 8.44. R6: router confiable y fan-out/fan-in durable acotado (2026-10-01)

**Problema demostrado.** La secuencia10 impone un prefijo y un fatal global.
Reinterpretarla como paralelo no representa dos ramas activas independientes ni
permite conservar una rama fallida mientras otra delega y espera aprobación.
Crear registros independientes pierde admisión/contabilidad ancestral atómica y
la pausa quiescente común. A8 exige ambos hechos en el mismo journal.

**Decisión y beneficio.** `ExAgent.Coordination.Flow.new/run/resume` define una
composición plana `kind: :router | :parallel`. Sus ramas usan los mismos descriptors
de hoja, referencias confiables y codec explícito que `Composition`. Cada rama
recibe el input raíz; su loop original puede ejecutar tools o delegar. Un router
elige un ID declarado mediante `select` host con `select_version` obligatorio.
Paralelo selecciona todas las ramas. `merge` opcional requiere `merge_version` y
recibe outcomes JSON ordenados por definición, nunca por orden de terminación.
Por defecto devuelve esa lista. Selector y merge son callbacks host **puros**;
los efectos externos pertenecen a tools con intent/outcome, autoridad y C7.
Una versión identifica el código confiable: el host debe cambiarla al cambiar
semántica; el digest no demuestra identidad de captures ni ejecuta callbacks.

La identidad portable propia `flow_definition_version: 1` liga ID/version,
kind, ramas, versiones host, políticas y cotas. `Record2/execution2` conserva el
journal existente; `Frame11` discrimina exclusivamente Flow. Retiene fases
idle/selecting/running/merging/completed/failed, selección ordenada, fallos
canónicos por rama y resultado/omisión raíz. Hojas Frame3, tool phases, preimágenes
Model/output y authorities Scope2 se reutilizan. El root no tiene Model,
intent/usage ficticios ni tool request inventada. Validación global comprueba
topología, selection, binding, fuente original, ledger, markers y límites antes
de cualquier claim o efecto. No convierte ni reetiqueta filas9/10.

**Políticas y ciclo de vida.** `failure_policy: :fail_fast` es el default; detiene
nuevas admisiones al primer fatal confirmado por orden estructural y drena lo ya
admitido. Una rama hermana drenada no recibe un fatal inventado: conserva raw y
fuente, y sólo el owner raíz puede cerrar failed después de todos sus workers
DOWN y del certificado global de efectos conocidos. `:collect` conserva cada
fallo confirmado en su rama, continúa las demás y permite un resultado completed
con outcomes failed/completed. El fatal local se deriva del Record original,
incluido agotamiento de retry ordinario confirmado por su reducer canónico.
Errores Model/root sin certificado y efectos sin resultado permanecen inciertos;
ninguna política los convierte en failed conocido ni habilita replay/refund.

Una aprobación abre el drain común: no se arrancan ramas en cola, las admitidas
terminan su trabajo conocido y root pausa sólo tras ACK de estado y todos DOWN.
C7 usa los mismos `get/decide/claim/recover` y hashes/policies actuales∩originales.
Partial approve sigue pending; dos resumers de la misma revisión sólo permiten un
ganador CAS antes de codec/IO. Ramas completed/failed históricas son datos y no
cargan codec ni repiten callbacks/Model/tools. Resume reconstruye sólo las hojas
running/suspended y sus delegados, una vez, desde JSON y host confiable nuevo.

El drain admite el batch derivado de una respuesta Model **ya confirmada** de otra
rama, aun si llega después del ask hermano. No inicia ramas sin nodo: un worker
registrado que alcanza DOWN antes de attach conserva not_started para después
de aprobar. Si se pierde un ACK de call_wait/node_suspend o del batch hermano,
recover explícito conserva el drain y sus fuentes; ready termina sólo las ramas
adjuntas pendientes y publica la pausa común antes de iniciar la cola. Un ask ya
persistido sigue pending sin inventar otro permiso. Model en vuelo/control sin
resultado permanecen uncertain y no autorizan esa reanudación ni refund.

Los plazos actuales de rama sólo limitan ramas seleccionadas que todavía pueden
ejecutar (incluidas las aún sin nodo); ramas descartadas o terminales son datos.
Root se comprueba siempre antes de un claim ejecutable. El claim intersecta su
plazo absoluto, y un ACK tardío revalida root/ramas activas antes de Scope,
resolver/codec y dispatch. El plazo efectivo de cada nodo se comprueba antes y
después de su codec. Se conserva el claim confirmado, sin refund o token de ACK
perdido fabricados, cuando el plazo ya venció.

Selector y merge tienen ACK de admisión **previo** al callback y ACK de resultado.
ACK perdido sólo admite retry del mismo comando; no prueba permiso de dispatch.
ACK tardío comprueba de nuevo el deadline actual antes del callback. Crash entre
admisión y resultado requiere recover explícito y queda uncertain, aunque el host
callback fuese puro; no se deduce resultado ni se vuelve a ejecutar. Crash tras
resultado confirmado de D y antes de admitir wrapper B sí puede recuperar ready
y consumir ese raw conocido. Active budget reserva el claim completo: pause/fin
conocidos devuelven sólo saldo confirmado; espera humana no lo consume y un claim
abandonado no recibe refund. Exact host counters cuentan intentos admitidos,
incluidos denied host outcomes; contador de callbacks/efectos externos es distinto.

**Cotas y capacidad.** Hay1..32 ramas y1..32 workers de rama concurrentes
(`max_concurrency`, default4). Cada resultado de rama y el merged tienen límites
JSON separados1..65,536 bytes (`max_branch_result_bytes`/`max_result_bytes`, ambos
default64KiB). Un batch de32 resultados64KiB no tiene garantizado caber en el
merged default64KiB ni en el journal8MiB: merge debe reducirlos o devuelve marker
y error de host conocidos; no se truncan. JSON exact/+1 se prueba en ambas
fronteras. Typed no portable conserva el marker checkpoint de su atestación
original; collect falla esa rama sin fabricar valor o repetir validación.

La reserva añade slots propios de outcomes/fallures futuros y merge, sobre la
reserva10 existente, sin tomar créditos de siblings. Los resultados ya son JSON
values acotados: no se multiplican otra vez como strings que contienen JSON.
Punteros fatales permiten escaping de tres IDs512bytes y errors≤4116bytes;
copias node/call terminales siguen en su pool original. Selección y merge guardan
su horizonte de recibos ACK y las ramas no resueltas su cierre. Una definición
de32 ramas vacía admite esos slots dentro de8MiB antes de Model IO; cada posterior
efecto sigue sujeto a capacidad exacta,255nodes/depth16 y256effects. Bounds
persistidos se revalidan al restaurar, sin ampliarlos. Payload ordinario1MiB,
slots tool durable64KiB, límites globales/cleanup/receipts y legacy permanecen.

**Alternativas e impacto.** No se añade graph DSL, scheduler distribuido, Flow
anidado, input mapping de grafos, Model supervisor ficticio ni otro circuito de
approvals. Un nuevo formato explícito evita que un lector10 acepte semántica de
paralelo por accidente. Es extensión para la major pendiente: usuarios existentes
mantienen Composition y sus filas9/10. Para adoptar Flow, construir la nueva
definición con las referencias de hoja, callbacks puros versionados y continuation
scoped; iniciar una fila nueva, sin migración silenciosa. `.branches` expone por
orden `{id,status,output,output_omitted,error}`; `.steps`, parcial, continuidad,
usage cualificado y contadores compartidos conservan la forma común. El estado
completed de collect no significa que todas sus ramas hayan tenido éxito.

**Observabilidad y verificación.** Cada rama usa run/Model/tool originales bajo
su root Flow. Delegación durable abre un único span tool→delegation→child sólo al
ejecutar/reanudar, y completed data-only no abre otro. El plugin público
`examples/flow_pipeline.exs` produce router + paralelo2 con D:7requests,
3intentos tool,2efectos y17spans nativos (18con parent aplicación); sin duplicar
accounting. Matriz causal incluye concurrencia real/desorden, authority, ACK
before/after/late, race CAS, C7/mixed/delegados, source/markers/typed, failed/unknown
drain, active budget y tres escenarios de VM sólo JSON. Logs, comandos/hashes,
regresión10/9 y estado de la revisión única en [R6 implementation](../development/r6-implementation.md).
Esta evidencia offline no prueba SQL/A8, provider/backend live ni el paquete
candidato; esos gates tienen recibos propios. Sin bump, commit o publicación.

### 8.45. Parche oficial Mint y floor de consumidores (2026-10-01)

**Problema demostrado y beneficio general.** El lock raíz conserva Mint1.10.1.
El CNA de sus mantenedores publicó el2026-09-28 tres vulnerabilidades que afectan
a versiones anteriores a1.10.2: framing de respuestas HTTP/1
([CVE-2026-94194](https://cna.erlef.org/cves/CVE-2026-94194.html)), amplificación de
headers HTTP/2 decodificados
([CVE-2026-91043](https://cna.erlef.org/cves/CVE-2026-91043.html)) y buffering de un
frame HTTP/2 antes de comprobar su tamaño declarado
([CVE-2026-92103](https://cna.erlef.org/cves/CVE-2026-92103.html)). Son problemas del
transporte compartido por consumidores, independientes de la aplicación ejemplo.
La versión oficial1.10.2 fue publicada el2026-09-29; el TAR verificado tiene SHA256
`3171931320e7abc6164093aa49e3b5f20dcd079b6dce4be23947dd1e42dbb68b`.

**Decisión y alternativas.** Elevar el floor directo existente a
`~>1.10 and >=1.10.2` y actualizar sólo el tuple Mint del lock raíz. HPAX1.0.4,
ReqLLM1.24 y los demás entries se conservan. Finch0.22 permite este parche mediante
su requisito vigente. Cambiar sólo el lock dejaría consumidores Hex sin protección;
Mint1.11 también corrige los advisories, pero introduciría cambios de transporte
adicionales sin necesidad. No se añade override, fork, patch, parser ni runtime.

**Impacto observable, SemVer y migración.** No cambia API, schema, eventos,
snapshots ni lifetimes de ExAgent. Resoluciones con pins Mint≤1.10.1 ahora rechazan;
el host debe actualizar su constraint y lock. Es un floor de seguridad de la
consolidación pendiente, sin bump o publicación por este trabajo. Un lock ya
instalado no se actualiza automáticamente. Los límites host postdecode y guards
inciertos siguen necesarios; el parche no certifica RAM dura predecode upstream.

**Verificación y límites.** El resolver oficial produjo el tuple; no se importa
su actualización incidental de HPAX. Una copia física post001+006 con el parche
ejecutó timeout/cancel HTTP reales, stream/tool envelope y handshake MCP HTTP:
14pases/61excluidos,7.2s exit0. Recibo017 conserva comando, tooling, fuentes y lock
`33a222bfe0df7fffcd78af2d0a7bcc61c0a762255fd05f690492da6433e7f2bc`.
Las exclusiones no son aceptación. Esa copia es anterior a los fixes009; la suite
integrada y los consumidores de la candidata tienen evidencia propia. Los fixes
upstream se atribuyen al release oficial, sin auditoría nueva de exploits HTTP/2
ni prueba de proveedor pago en este focal.

### 8.46. Aceptación equivalente Langfuse/Opik y proyección opcional (2026-10-02)

**Problema demostrado:** la fuente pública de Opik consume atributos de span,
regenera IDs UUIDv7 y envía atributos desconocidos a `input`. Una simple sustitución
del endpoint no preserva la ubicación de diagnósticos/recursos esperada por A10.
El usuario requiere ahora igual profundidad de aceptación en ambos backends;
la aceptación anterior de una sola referencia no cumple ese mandato.

**Decisión y beneficio general:** mantener OTel neutral en el core. La receta
experimental aislada propiedad de la aplicación admite un módulo opcional
`:request_profile` con `project/1` sobre el mapa del converter público stock,
antes de sus cotas de spans/ETF y del cliente gRPC generado oficial. Su ausencia
conserva la identidad. El perfil concreto Opik utiliza el prefijo público
`opik.metadata` para conservar los escalares nativos y recursos, sus tipos y
correlación; las inferencias proyectan modelo/provider/uso sin sumar padres.
No modifica IDs/parentage/nombres/tiempos/estados, no captura contenido y no añade
argumentos ficticios para forzar el tipo tool. Los tools se diagnostican como
`general` mediante sus atributos de operación/estado.

**Alternativas:** atributos Opik en el core acoplan toda aplicación al backend;
inventar contenido o reemplazar IDs nativos cambia lo observado; un parser/encoder
privado rompe el mandato stock. Un Collector contrib con transformación añade
otro binario/perfil que este escenario no necesita. El callback de aplicación
reutiliza el converter oficial y las fronteras de ownership ya aceptadas.

**Impacto y migración:** extensión aditiva de una receta opcional, sin cambio de
contrato del runtime, snapshot/C7, default SDK o dependencia de biblioteca. Las
aplicaciones que no suministran el módulo mantienen la ruta previa. Este perfil
admite expansión hasta64atributos y65,536ETF por traza antes de escribir; cada
lote conserva8spans/65,536ETF y el preflight HTTP opaco. No es una garantía de RAM
predecode ni retención durable cloud. Una nueva instancia/perfil requiere su
propia aceptación; el código público fijado no identifica el build Cloud.

**Verificación requerida:** controls offline que rechacen mapeos incompletos,
tipos false/int incorrectos, IDs/parentage/estados/privacidad/unidades alterados;
preflight de la candidata física y una ola nativa Opik de18+15spans/cincoPOST;
lectura independiente de33spans y sus dos trazas, seguida de UI autenticada.
Las pruebas y recibos de ambos backends son separados; ACK/API no aceptan UI
ni factura. Estado y limitaciones en [evaluación](../development/backend-evaluation.md)
y [roadmap](../development/roadmap.md).

El preflight descubrió además un fallo de la receta IPC: con el IO por defecto,
la cabecera packet4 de longitud29917 (`00 00 74 dd`) espera más bytes como UTF-8;
la cabecera22447 sí se consume. El control aislado reproduce el fallo sin SDK,
backend ni payload privado. El worker configura su propio IO como binario/Latin1
antes de leer; mantiene safe ETF, las cotas y el cliente stock. Es una corrección
del framing interno de la receta, no un parser OTLP ni cambio de SDK/global.
La fuente anterior y sus recibos se conservan; las cabeceras y el A10 completo
deben verificarse sobre la derivada corregida antes de la nueva ola cloud.

**Resultado observado:** candidata025 pasa33spans/cinco lotes nativos y API
33/33,667atributos/12modelos, incluyendo correspondencia UUID/edges/recursos/
tipos/uso/privacy. Opik guardó el primer lote8 de las olasHTTP500ms/1s aunque
el Collector perdió el ACK; la segunda registra timeout explícito. Un fixture
con respuesta700ms reproduce el fallo500ms y pasa con3s. El perfil cualificado
admiteHTTP3s/RPC3.5s/VM5s/export20s/owner28s y conserva Collector30s/stop2s,
dos trazas/cincoPOST/batch8/64KiB, sin retry o queue. Son cotas del perfil de
aplicación, no cambios al default de biblioteca ni garantía de latencia. No ampliar
el guard del launcher para cubrir un perfil mal combinado. Rojo/ACK perdido se
preserva y no se infiere ausencia de escritura. La UI autenticada posterior
acepta12casos/248atributos y siete vistas reales inspeccionadas con los mismos
oráculos que Langfuse: pausa/resume, IDs, retries, usage/quality/source/cents y
privacy. Fuente/recibo UI e0a9be73…3e0f9 en OPIK-ACCEPTANCE del checkout.
Fallos intermitentes de navegación/captura y recortes físicos quedan declarados;
IDs/cents exactos se cotejan en líneas renderizadas y selección URL. No se
certifica estabilidad de UI ni se sustituye UI por API. Revisión024 única0P1/2P2: ejecución
real de driver/helpers y cleanup API corregidos por el dueño con fronteras
causales, sin segunda revisión. El delta de plazos tiene evidencia propia.

### 8.47. Subtotal conocido ante usage terminal incompleto (2026-10-02)

**Problema demostrado:** un Model custom con streaming entrega usage acumulado
completo valorado en11cents y termina con un usage no nil sin métricas. El Scope
preservaba los tokens pero borraba el precio anterior. Con accounting estimado y
presupuesto10cents admitía un efecto y otra petición; un delegado fallido perdía
el mismo subtotal en su ancestro. Los contadores host seguían siendo exactos.

**Decisión y beneficio:** conservar el precio anterior por descriptor sólo si la
nueva muestra carece de evidencia suficiente para esa fuente de precio. El coste
resultante conserva subtotal11 con disponibilidad parcial y `cents` nil; la
admisión estimada puede detenerse con esa evidencia conocida. Una nueva estimación
explícita, incluido cero o unknown/error con métricas utilizables, tiene precedencia.
No cambiar el guard del estimator de aridad1 entre identidades de Model distintas.

**Alternativas:** borrar el precio pierde evidencia de presupuesto; sumar muestras
duplica usage acumulado; recalcular métricas ausentes las presenta como observadas.
La corrección reutiliza el ledger y la calificación actuales sin otra representación.

**Impacto, migración y verificación:** bugfix del contrato acumulativo de Model,
sin cambio de API, defaults, esquema persistido o dependencias. No exige migrar
snapshots ni configurar otra fuente de precio. Tres oráculos fallan sobre026;
cinco casos causales y25 adyacentes pasan en la corrección privada integrada con
SHA idéntico. Nil y cero completo conservan su comportamiento. El stock ReqLLM
actual no emite esa muestra intermedia: no atribuirle el trigger ni invalidar G2/G4
anteriores. Evidencia y límites en el registro crítico027 del checkout.

### 8.48. Aprobaciones previas durante otra ronda de Flow (2026-10-02)

**Problema demostrado:** dos ramas pausan y reciben aprobación. Al reanudar, A
consume su primera aprobación y abre un nuevo ask mientras B todavía debe consumir
la anterior. La frontera pasa a draining/approval y call_prepared rechazaba B al
exigir open. El record válido queda bloqueado también después de recover público;
el efecto ya confirmado de A se conserva. Una sola ronda no expone este caso.

**Decisión y beneficio:** en Frame11 permitir preparar una llamada ya aprobada
durante draining por aprobación, únicamente sin fatal confirmado. Mantener rama
running, autoridad/binding exactos y guards de owner, intento, fence, epoch,
lease y ACK. Permite drenar ramas admitidas sin bloquear nuevas rondas, ni crear
aprobación para otra llamada. Current deny, pending/closed/suspended y fatal
continúan rechazando; Frame9/10 conservan sus guards.

**Alternativas:** serializar aprobaciones impone una barrera nueva al paralelo;
recrear permisos cambia evidencia histórica. El delta conserva el drenaje de R6.

**Impacto, migración y verificación:** bugfix de transición sin formato/API nuevo
ni migración JSON. Un record auténtico previo se restaura y completa en otra VM:
5requests/3tools, sólo2 efectos nuevos, sin repetir Model o efecto confirmado.
Ocho casos finales pasan con warnings-as-errors, incluyendo rondas, deny, binding,
fatal, ACK incierto y delegado; las fuentes integradas coinciden con sus SHA.
Las intent inciertas siguen bloqueando resume y no reciben refund de presupuesto.
No prometer revivir records expirados o agotados. El helper final sólo cambió
formato/alias después del restore observado: esa ejecución conserva su identidad
previa, separada de la matriz final. Recibos y limitaciones en revisión027.

### 8.49. Instrucciones canónicas en hojas de coordinación (2026-10-02)

**Problema demostrado:** los E2E reales de router, paralelo y Composition fallan
con invalid_record antes de admitir el primer Model. El loop incluye las
instrucciones del agente como partes System antes de User en la primera Request;
el certificado de evidencia de la hoja exigía una lista con sólo User. Las
pruebas anteriores con templates sin instrucciones no exponían la contradicción.

**Decisión y beneficio:** aceptar exclusivamente un prefijo de partes System
seguido de una única parte User, cuya entrada continúa ligada exactamente al
paso/delegación y run_id. El codec de mensajes conserva y valida las instrucciones;
RequestData y la evidencia posterior mantienen sus hashes y correlaciones.
Secuencia, router y fan-out pueden usar los mismos templates instruidos que el
loop ordinario. Un System posterior al usuario, dos User o partes de otro tipo
siguen rechazándose. No ampliar permisos, Model/root guards ni ejecución terminal.

**Alternativas:** quitar instrucciones o moverlas al texto del usuario altera su
semántica y oculta el defecto; aceptar cualquier conjunto de partes debilita el
binding del input. El cambio corrige la comprobación sobre el formato vigente.

**Impacto y migración:** bugfix del certificado, sin API, schema/versiones, defaults
ni dependencia nuevos. Los records válidos anteriores mantienen su significado;
no hay datos previos que migrar, pues la escritura con ese prefijo se rechazaba.

**Verificación:** stock con clave sintética y callback que bloquea antes de IO
reproduce invalid_record con instrucciones; sin ellas alcanza el callback. El
parche permite ambos, sin HTTP. Tres regresiones API prueban secuencia/router/
paralelo, dos instrucciones conservadas, counters y lectura completed sin IO,
además de corrupciones con segundo User/System tardío. Pasan exit0 sin warnings;
45 casos adyacentes pasan y se conservan los fallos iniciales del fixture nuevo.
Las repeticiones real13–15 se registran por fuente en la aceptación028, sin
contar la preparación offline como aceptación de proveedor.

### 8.50. Revisión completa de dependencias antes de publicar (2026-10-03)

**Problema y beneficio general.** El usuario solicita comprobar todas las
dependencias tras actualizar ReqLLM. Hex y el resolver muestran doce versiones
posteriores entre43paquetes, no sólo el backend. La adopción conjunta evita que
el checkout cualifique un transporte viejo mientras consumidores nuevos resuelven
otro; actualizar los mínimos publicados evita conservar una combinación inferior.

**Decisión y alternativas.** Adoptar once releases oficiales, con Finch0.24,
Mint1.11 y HPAX1.1 juntos; JSV0.25.x, Ecto3.14.2, exporter test1.11 y tooling
ExDoc0.40.4. Sólo gproc1.3 queda fuera: grpcbox0.18 fija~>1.2.0. No forzar overrides,
forks ni paquetes Git. Cambiar sólo el lock no protege consumidores; exigir que
cada dependencia esté en su última release aunque el grafo la rechace rompería
compatibilidad declarada. La [revisión](../development/dependencies.md) conserva
tabla, fuentes, límites y verificación con identidad nueva.

**Impacto y migración.** No cambian APIs/schemas/eventos/snapshots ni guards de
ExAgent, y el mínimo Elixir sigue1.18. Aplicaciones con constraints inferiores a
Finch0.24/Mint1.11/HPAX1.1/JSV0.25 deben actualizarlos antes de instalar v2; no se
modifica un consumidor original. Exporter1.11 corrige booleans protobuf, por lo
que los controles nativos cambian de strings a bool_value. SDK/API siguen iguales
y opt-in. JSV conserva extensión codepoints/igualdad numérica y guards de callbacks;
Texture2 cambia matching URI, sin habilitar resolvers o formatos nuevos. El cambio
pertenece a la major pendiente, sin bump ni publicación automática.

**Verificación.** Resolver, API pública y outdated cubren todos los43tuples;
hex.audit0,42últimas estables/1bloqueada.76fronteras schema/output/MCP y7OTLP pasan;
FULL1.18/1.20 nuevos2.177pases/0fallos/28excl cada uno; bin/check nueve fases0.
Ocho consumidores sin lock56contratos/46comandos0, strictdeps rojo stock;
PG17.4 nuevo14fases/cleanup. G2 cubre14escenarios con12pases iniciales y dos
controles length tras corregir sólo estímulo; fallo inicial preservado.
No reinterpretar receipts1.24/1.26 anteriores ni afirmar que estar actualizado
elimina los diagnósticos stock o garantiza cualquier backend.

### 8.51. Ownership de spans ReqLLM/ExAgent antes de publicar (2026-10-03)

**Problema demostrado:** activar el bridge OTel ReqLLM1.26 junto a la observación
Model de ExAgent produce dos generaciones anidadas para una petición; sumarlas
duplica tokens observados aunque el resultado/ledger no cambia. Por defecto el
bridge ReqLLM no se activa y ExAgent no lo instala. El solapamiento es real en
esa configuración explícita, no una segunda conexión cloud automática.

**Evaluación y beneficio general:** recomendar un único productor ExAgent para
sus runs. ReqLLM conserva eventos nativos y datos de Response públicos. La
[comparación](../development/backend-evaluation.md#reqllm-and-exagent-instrumentation-ownership)
reconoce ventajas del cliente ReqLLM —timing/métricas/atributos— y responsabilidades
propias de ExAgent: operaciones, identidad durable, uso cualificado, privacy,
cancelación y Models custom. BoundedProcessor/exporter pertenece a otra frontera.
No atribuir al usuario una elección nueva ni mantener código por inversión pasada.

**Alternativas:** ReqLLM-only pierde la ejecución del framework. ExAgent para
orquestación y ReqLLM como único productor de generación puede reducir mapping,
pero requiere preservar identidad, guards/estado Model frente al resultado del
proveedor, accounting, worker death y modelos no ReqLLM. Attach global y políticas
de contenido distintas impiden presentar la mezcla actual como reparto automático.
No introducir un modo duplicado permanente, fork o acceso al ETS privado.

**Impacto y migración:** evaluación/configuración documentada, sin cambios de API,
schemas, eventos, defaults, snapshots, versión ni runtime. Usar observability
ExAgent sin attach OTel ReqLLM para sus ejecuciones. Los hosts que activan ambos
deben revisar ownership al configurar el arranque; la biblioteca no desactiva
handlers ajenos. La aceptación equivalente Langfuse/Opik sigue ligada al perfil
ExAgent; una sustitución futura debe cualificar las fronteras afectadas en ambos.

**Verificación:** cuatro controles stock/local HTTP-SSE con SDK nativo pasan
sync/public stream × ReqLLM bridge off/on. Una petición; dos tokens output reales
del fixture; suma de generaciones2 con ExAgent y4 al activar ambos. Parentesco,
trace ID, counters y ausencia de contenido/clave comprobados. Rojo del fixture
por tags públicos/claves atom/string y disponibilidad de input conservado; no
se alteran guards ni fuentes runtime. No es prueba de todos los paths ReqLLM,
cloud billing o nueva aceptación UI. No repetir FULL/G2/G3/G4 por esta evaluación.

### 8.52. Reparto de instrumentación por contexto con ReqLLM stock (2026-10-03)

**Encargo y problema:** el usuario elige ExAgent como único productor de spans
en sus ejecuciones y autoriza analizar/implementar una combinación sin solapamiento.
8.51 demuestra la duplicación explícita. Sólo documentar no activar el bridge
no resuelve aplicaciones que también hacen llamadas standalone a ReqLLM.

**Decisión:** integración host opt-in `ExAgent.Observability.ReqLLM.attach/1`,
implementando el behaviour público ReqLLM.OpenTelemetry.Adapter. Dentro de un
contexto Model ExAgent conserva aquel span, añade sólo atributos de petición/
respuesta y timing permitidos, y no crea/finaliza otro span ni cambia uso/coste/
estado/contenido. Fuera delega al OTelAdapter público stock, incluidos tools y
métricas opcionales. El host sigue controlando attach, SDK, exporter y credenciales.
El contexto ephemeral propaga ownership a workers sync/stream; no va a Store.

**Alternativas:** detach/reattach global introduce carreras y pérdida de trazas;
filtrar spans al exportar ya ha creado datos/estado redundantes; reemplazar el
span Model pierde aceptación/guards y Models custom. No modificar ReqLLM, usar
su ETS privado, instalar un SDK o mantener dos modos de accounting. Si se detecta
un bridge ReqLLM incompatible en el adapter ReqLLM observado, rechazar antes de IO con
observability_conflict en vez de ejecutar y duplicar silenciosamente.

**Impacto y migración:** cambio del contrato de configuración para la
major pendiente; hosts con ambos bridges deben sustituir ReqLLM attach por el
attach integrado. Hosts sin el bridge siguen igual. Los payloads de telemetría
ReqLLM del adapter se fuerzan a none incluso ante configuración global raw;
contenido opt-in conserva el redactor ExAgent. Accounting/schemas/snapshots no
cambian. La configuración de handlers es de arranque, no una mutación concurrente
durante peticiones. Guards conocidos no pueden controlar instrumentaciones
arbitrarias de terceros. NativeAPI sin SDK sigue no-op.

El tracking ETS pertenece al bridge stock y conserva su limitación: una muerte
sin terminal requiere prune público periódico propiedad del host. No prometer
que nuestro watcher elimine esa entrada upstream; sí cierra el span ExAgent.
Métricas sólo si el host dispone de las APIs que comprueba ReqLLM; no afirmar
aceptación de un exporter de métricas desde una prueba de spans.

**Verificación local:** 21 casos stock/local HTTP-SSE + SDK pasan: sync/stream sin y
con integración, standalone sync/stream, concurrencia por barrera, conflicto antes
de IO, uso/pricing único, estado de rechazo ExAgent, raw global, projection adversa,
sampler/named provider y owner death/prune en ambas superficies. Estos 21 están
incluidos en 146 focales de observabilidad/ReqLLM/timeout/stream/host, sin fallos
en Elixir 1.20/OTP 29 y 1.18/OTP 28 con fuentes idénticas. La rutina local 1.20
pasa sus nueve fases y la suite completa: 2198 pasan, cero fallos, 28 exclusiones.
Cuatro consumidores limpios pasan 28 contratos; strictdeps conserva warnings
stock TOML/WebSockex/gproc. No inferir API/UI o métricas nuevas del A10 anterior.
El [recibo](https://github.com/akorda-software/exagent/blob/codex/v2-candidate-029/docs/orchestration/2026-10-01-v2-codex/OBSERVABILITY-COMBINATION.md)
conserva identidad de las olas, fuentes y límites.

### 8.53. Fronteras de consumidor Dragonex con OpenRouter y estado tipado (2026-10-03)

**Estado:** Aceptada; extensión local, sin publicación ni reapertura de R9.

**Problema observado:** Dragonex necesitaba herramientas Chat con un proveedor
OpenRouter fijado, mientras el perfil cualificado solo admitía OpenAI. Además,
su Store reconstruía un World antes de que Session validara el snapshot JSON,
provocando `invalid_snapshot`. No debe declarar capacidades inexistentes,
parchear ReqLLM ni saltarse la validación para integrar el consumidor.

**Decisión:** `:openrouter_chat_tools_v1` opt-in exige wire Chat explícito,
herramientas declaradas y razonamiento desactivado o none con evidencia vigente.
Forward de opciones públicas stock: routing acotado order/only/ignore y flags
booleanos, attribution sin CR/LF. El envelope obligatorio y validación lógica
local permanecen; ningún pass-through extra, perfil genérico o native JSON queda
habilitado. None mantiene max_tokens único porque el schema público OpenRouter
no acepta max_completion_tokens. OpenAI conserva su contrato. El binding no
secreto incluye routing, tanto en disabled como none, antes del primer request.
Las respuestas OpenRouter escriben continuation4 con routing y modo explícitos;
el historial no puede cambiar de ruta. OpenAI mantiene sus lectores1–3; el nuevo
perfil rechaza historial routed previo sin binding, sin migración por conjetura.
Attribution no forma parte de la identidad de routing.

Session acepta un `shared_state_codec` del host, con encode/decode puros y retornos
explícitos. Encode produce JSON portable; decode ocurre tras validar estructura,
identidad, roster, identidad de política y bindings de continuación del snapshot,
antes de restaurar la política con estado tipado. Esas comprobaciones previas son
puras y no ejecutan el decoder ni consultan el Store de continuaciones.
El codec no se escribe en el checkpoint ni se elige por bytes almacenados.
Errores de callback fallan sin divulgar datos; encode fallido conserva bloqueo
de checkpoint no confirmado y no reejecuta cambios. Sin codec rige el JSON actual.

**Alternativas:** mentir sobre el proveedor o reasoning haría falsa la
cualificación; un parser/transport privado violaría el stock-only aceptado; un
decoder dentro de Store se ejecuta demasiado pronto. El codec explícito sirve
a cualquier host con structs, sin conocer World ni reglas del consumidor.

**Verificación y límites:** pruebas HTTP buffered y SSE reales locales recorren
envelope→tool→history→texto con routing y un solo efecto; guards previos y native
JSON siguen cerrados. Codec se verifica con ETS/reinicio/cursor, identidad falsa
antes de decode, encode no portable y callback fallido. El recibo81/81 y el smoke
DeepSeek4.1/Decart pertenecen al consumidor que preparó la extensión; la integración
actual añade negativos de routing antes del codec, aprobación/primer request
incierto, historial y política/bindings Session antes de decode. MiMo/io.net solo
pasa con Hex1.2 del consumidor: stock ReqLLM1.26 no ofrece reasoning.enabled:false.
No habilita reasoning continuation, certifica contabilidad observada/billing,
garantiza RAM upstream ni sustituye la cualificación de cada modelo/proveedor.

### 8.54 Cierre operativo de métricas y transporte HTTP aislado — 2026-10-03

**Problema:** ReqLLM1.26 exige aridades de métricas distintas de las APIs0.6
publicadas; el shutdown HTTP stock1.11 deja perfiles/sockets vivos. Limitar
reinicios no libera la petición original. Ambos impiden usar esas rutas como si
estuvieran cualificadas para operación prolongada.

**Decisión:** el único Adapter integrado usa get_meter/1, lookup_instrument/2,
create_histogram/3 y record/5 públicos. `metrics: [models: [labels]]` es opt-in;
máximo32 modelos de host, desconocidos="other", cuatro instrumentos cerrados,
error fijo y input/output. Sin IDs/endpoints/contenido como dimensiones, sin cache
propia ni startup implícito. Tokens siguen normalizados; duraciones en segundos.
Reader/exporter/SDK son del host. El API experimental es opcional/runtime false;
su SDK sólo se añade a tests de la biblioteca. Ausencia/reinicio/fallo descarta
métricas sin alterar ejecución o tracing.

El control de restart detectó que get_tracer cacheado podía conservar el tracer
del SDK anterior. El default ExAgent consulta ahora otel_tracer_provider.get_tracer/3
público por span; sigue la instancia viva sin caché propia. Un tracer explícito
sigue bajo ownership del host, que debe reemplazarlo al recrear su proveedor.
La regresión reinicia el SDK con un processor nuevo y exige exactamente los dos
spans de un run. No se manipula persistent_term ni configuración desde el core.

La receta de VM por batch añade HTTP protobuf: transmite la tabla nativa SDK
y su recurso por IPC propio finito; el child llama init/export/shutdown oficiales.
El launcher registrado mata/recolecta esa VM también tras éxito, cerrando perfil,
socket y átomos de la VM. No inspecciona estados privados, codifica OTLP ni toca
inets del host. ETF HTTP admite símbolos del SDK del host sólo en la VM efímera,
con65,536bytes; no es formato de Store ni entrada externa. gRPC conserva safe ETF.
Stock HTTP descarta partial_success: se informa transport_ok y aceptación de
spans desconocida, sin transformar un2xx en un recibo durable.

**Alternativas:** esperar arreglos upstream mantiene indisponibles las rutas;
parche/shim/parser propio incumpliría stock-only. Una VM por batch aporta ownership
completo a baja cadencia, con coste de startup y límite1–8spans/1VM, y permanece
receta explícita. No se hace default ni se promete alto throughput/predecode RAM.

**Impacto/migración:** métricas antes ausentes se pueden activar explícitamente
con paquetes0.6 y reader del host; configuración previa sigue off. Para HTTP aislado
usar vm_http_worker y configuración pública específica del signal, con URL completa.
El HTTP directo stock conserva su fuga: su corrección upstream sigue pendiente.
Los warnings de dependencias siguen requiriendo releases oficiales compatibles.

**Verificación:** SDK/reader/exporter de prueba reales comprueban unidades,
sum/count de los cuatro histogramas, cardinalidad, default off, restart y bridge
único. HTTP stock sobre loopback comprueba spans, correlación/privacy, path/headers,
2xx/503/partial,3ciclos y cierre de POST retenido por deadline/owner kill. Estas
pruebas no reemplazan API/UI cloud, cuyo recibo A10 permanece identificado aparte.

### 8.55. Reasoning activo con tools en OpenRouter (2026-11-16)

**Estado:** implementado y verificado offline + live acotado; sin publicar.

**Problema demostrado:** todo perfil de tools exigía reasoning desactivado o
`none`. En el catálogo OpenRouter vigente casi todos los modelos con tools
razonan, y Claude 5.x no admite desactivarlo («Reasoning is mandatory») ni
`tool_choice` forzado (400). ExAgent no podía ejecutar tools con esos modelos.

**Decisión:** `reasoning_mode: :enabled` sólo con `:openrouter_chat_tools_v1` y
`reasoning.enabled: true` declarado. Stock ReqLLM ya devuelve y reenvía los
`reasoning_details` de OpenRouter; el adapter deja de rechazarlos en este modo,
los guarda en continuation4 (`reasoning_mode: "enabled"`) y los reenvía sin
transformar. `reasoning_effort` opcional se valida contra los valores declarados
antes de IO. En este modo el `tool_choice` forzado se sustituye por `auto`: el
loop ya reintenta una respuesta de texto sin output tool y nunca ejecuta calls
en el paso final. El binding persistido registra el modo; historial de otro modo
es foreign. Disabled/none, OpenAI y el sobre obligatorio no cambian.

**Alternativas:** parser/fork propio de reasoning (viola stock-only); habilitarlo
para OpenAI Chat (no devuelve reasoning reenviable); mantener `tool_choice`
forzado (400 en Claude 5.x); stripping del reasoning (rompe firmas).

**Impacto/migración:** aditivo y opt-in. Lectores anteriores rechazan
continuation4 `enabled` (fail-closed). Límites: proveedores que validan el
prefijo firmado pueden rechazar compaction; conviene fijar upstream (se observó
una vez `invalid_tool_arguments` con routing libre); stream mantiene
`max_tokens` ≤ 4096 incluyendo reasoning.

**Verificación:** 8 tests offline con transporte fixture (replay de firma,
`auto`, effort, typed output con retry, paso final, negativos de admisión,
historial foreign, binding y regresión: respuesta sin continuation en modos sin
reasoning, detectada por la revisión independiente). Live OpenRouter: Sonnet 5.5 y DeepSeek V4.1 Flash
en texto, Ecto tipado, `on_max_steps: :final`, streaming, Server multi-turno y
roundtrip JSON; firmas de Sonnet reenviadas en tres requests.

### 8.56. Reutilización de resúmenes de compactación (2026-11-16)

**Orden al cambiar de turno (2026-11-22).** Un usuario indicó Madrid y una
herramienta actualizó la ruta a Valencia. Al llegar otra pregunta, el usuario
anterior pasó a ser resumible. Reutilizar el memo puso Madrid después de
Valencia tanto en la petición como en la entrada de una fusión. Ahora las
posiciones cubiertas deben formar el prefijo de las posiciones elegibles.
Puede haber instrucciones conservadas entre ellas. Si aparece una posición
anterior, se reconstruye el resumen desde los originales, también cuando la
proyección con el memo habría cabido. Corregir sólo la fusión dejaba el error
en las peticiones que reutilizaban el texto. LangMem delimita el crecimiento
incremental por el último mensaje resumido. En ExAgent esa frontera se
comprueba sobre las posiciones elegibles porque el usuario activo puede
cambiar entre dos consultas.
[Resumen incremental de LangMem](https://github.com/langchain-ai/langmem/blob/main/src/langmem/short_term/summarization.py)

**Selección de mensajes (2026-11-22).** Recorrer los grupos validados desde
el final permite localizar el turno de usuario activo y el corte de la ventana
en la misma pasada. Si el corte atraviesa una llamada y sus resultados, se
conserva el grupo completo. Sólo se generan posiciones para los grupos que
el resumidor puede sustituir. En historiales largos esto ahorra las listas
intermedias de rangos y pares. Se mantiene la validación previa al contador
personalizado. El recorrido inverso queda en la selección. La historia pública
sigue en orden cronológico. Jido AI también distingue entre el orden de
recorrido interno y el orden de los mensajes que recibe el modelo.
[Contexto de Jido AI](https://jido-ai.hexdocs.pm/Jido.AI.Context.html#append/2)

**Esquema de salida nativa (2026-11-22).** El adaptador stock de ReqLLM
enviaba el mismo esquema de Ecto como herramienta de salida o en
`response_format.json_schema.schema`. El umbral de compactación sólo lo
contaba en la primera modalidad. Ahora el contador por defecto suma el
tamaño JSON del esquema nativo con la misma aproximación de cuatro bytes
por token. Calcula ese coste fijo una vez por petición para evaluar tanto
la historia como la proyección de un resumen guardado. Las instrucciones
que ya están en los mensajes se cuentan allí. Estimar todo el cuerpo HTTP
introduciría detalles de cada proveedor. Un contador propio puede aplicar
su tokenizador y sigue siendo responsable del total. Jido AI también pasa
el esquema como argumento a la generación de objetos, y OpenAI documenta
el formato de respuesta estructurada por separado de las llamadas a herramientas.
[Generación de objetos en Jido AI](https://jido-ai.hexdocs.pm/Jido.AI.html)
· [Salidas estructuradas de OpenAI](https://developers.openai.com/api/docs/guides/structured-outputs)

**Resumen en blanco (2026-11-22).** En una consulta sobre un recibo, una
respuesta de sólo espacios ocultaba el recibo al modelo. El memo la
reutilizaba incluso después de recuperarse el resumidor. Se comprueba que
el texto contenga al menos un carácter después de `String.trim_leading/1`,
tanto al producirlo como al consultar una entrada creada por la versión
anterior. Se conservan los bytes del resumen válido. Validar sólo al
escribir dejaría el fallo activo en un memo vivo tras la actualización.
La decisión concierne a la proyección de la petición. Jido AI también
distingue la historia de su proyección y LangMem conserva el resumen y los
identificadores de los mensajes que cubre. El contenido semántico de un
resumen con texto sigue siendo responsabilidad del resumidor.
[Contexto de Jido AI](https://jido-ai.hexdocs.pm/Jido.AI.Context.html)
· [Resumen acumulado en LangMem](https://github.com/langchain-ai/langmem/blob/main/src/langmem/short_term/summarization.py)

**Problema:** `Compaction.Summary` recalcula desde la historia canónica en cada
request; pasado el umbral llamaba al resumidor en cada paso y cambiaba el
prefijo, anulando la caché del proveedor (test de loop: 5 llamadas en 8 pasos).

**Decisión:** opción `:memo` con `ExAgent.Compaction.Memo` (Agent acotado,
evicción FIFO). Clave: hash del primer mensaje (incluye run_id y timestamps);
entrada `{indices, digest, summary}` válida sólo si esas posiciones son las
primeras reemplazables y conservan el mismo digest. Si resumen + nuevos cabe en el umbral se reutiliza sin llamada;
si no, se resume el resumen previo junto con los mensajes nuevos. Toda
proyección sigue pasando `Projection.validate`. Memo caído/ausente → resumen
normal. `Projection.old_indices/2` factoriza `partition/2` sin cambiar su
resultado.

**Alternativas:** guardar el resumen en la historia canónica (cambia el
contrato append-only y la persistencia); slot de estado por capability (API
nueva más amplia sin segundo consumidor).

**Verificación:** 9 tests (reuso/merge, nuevo turno de usuario, sin memo,
historia editada, no_change y error no guardados, memo caído, opción inválida,
evicción, loop 5→≤2 llamadas) y los 75 tests previos de compaction.

### 8.57. Timeout y concurrencia por tool (2026-11-16)

**Problema:** un único `tool_timeout` para todas las tools y ejecución siempre
concurrente: una tool lenta legítima obligaba a subir el timeout de todas, y
tools que mutan estado compartido no podían ordenarse.

**Decisión:** campos `timeout` (ms, `nil` = `tool_timeout`) y `concurrency`
(`:parallel` | `:exclusive`) en `ExAgent.Tool`. El batch se divide en grupos
consecutivos: las calls paralelas consecutivas comparten grupo; una exclusiva es
su propio grupo. El timeout de `Task.async_stream` es el mayor del grupo,
acotado por el deadline. Al arrancar cada tarea se calcula cuánto queda hasta
ese deadline, incluida la espera por una plaza. Si el menor de ese tiempo y el
timeout de la herramienta vence antes que el temporizador del stream, se usa
`:timer.kill_after` con el mismo resultado `{:exit, :timeout}`. Los resultados
siguen el orden de llamada. Con tools por defecto hay un único
grupo, idéntico al comportamiento previo. No entran en `definition/1` ni en
fingerprints: un resume usa la definición actual, aunque supere el
`tool_timeout` persistido (documentado). Una call pendiente de aprobación no
retiene las posteriores: el orden aplica a las calls ejecutadas en un intento.

Si una tarea termina sin devolver su duración, el evento y la telemetría
conservan un valor numérico con el tiempo transcurrido del lote y
`duration_measured: false`. El timeout configurado podía inflar la latencia
incluso en una caída inmediata. Los histogramas por herramienta pueden
seleccionar las muestras con `duration_measured: true`.

El constructor exige también un entero positivo en milisegundos para el
`tool_timeout` global. Con `nil` se observó una petición al modelo antes del
fallo de ejecución y con cero pudo empezar la herramienta. Omitir la opción
selecciona 30 segundos. Los hosts que usaban `:infinity` en ejecuciones
volátiles deben elegir un plazo finito. La prueba de construcción incluye
`4_294_967_296` ms, valor que admite el temporizador de esta ruta.

La selección de herramientas por petición vuelve a validar `timeout`,
`concurrency` y `max_retries` después del callback de selección. Un tipo
incorrecto en este punto permitía reintentos adicionales o hacía que el
runtime aplicase su timeout o concurrencia por defecto. El run devuelve
`{:invalid_tool_control, nombre, campo}` antes de pedir trabajo al modelo.

**Verificación:** 8 tests: exclusiva sin solapamiento con paralelas antes y
después, timeout por tool que mata sólo su call (`:unknown`), timeout mayor que
el default, timeouts distintos concurrentes, grupo mixto que mata sólo la call
vencida, batch por defecto concurrente, validación y definición inalterada.

### 8.58. Higiene de resultados y bucles de tools (2026-11-16)

**Posición del aviso de repetición (2026-11-22).** En un turno con 40
llamadas y 32 KiB de razonamiento por respuesta, construir claves a partir
de las respuestas completas encarecía la preparación de cada petición.
El guard ya conoce la posición del mensaje al contar las llamadas desde
el último turno de usuario. Utiliza esa posición cuando trabaja sobre el
historial canónico. Si los argumentos van cambiando y aún no hay avisos,
devuelve el estado recibido. Para una petición reescrita con avisos sigue
agrupando respuestas iguales, incluidas sus apariciones anteriores al
umbral. Un índice canónico podría señalar otro mensaje tras compactar.
La cuenta se reconstruye en cada petición, también al importar JSON.

Jido AI permite acotar las iteraciones de ReAct por petición. En ExAgent
`:max_steps` limita los pasos y `RepeatGuard` ofrece al modelo información
para decidir si repetir. Las pruebas comprueban el aviso y las llamadas
efectivamente ejecutadas por separado.
[Configuración de ReAct en Jido AI](https://jido-ai.hexdocs.pm/configuration_reference.html)

**Coste del filtro de herramientas (2026-11-22).** Al contar llamadas,
`RepeatGuard` indexaba la respuesta completa, incluido su razonamiento,
aunque todas sus herramientas estuvieran excluidas. Dos respuestas iguales
producen las mismas llamadas para un filtro dado. Si la lista está vacía,
ninguna copia de esa respuesta puede generar un aviso. Para las respuestas
vigiladas se conservan también las apariciones previas al umbral, necesarias
para situar cada aviso tras la compactación. Cuando ya existe un aviso,
la búsqueda de su posición sigue examinando la proyección. El caso de
llamadas alternas documentado en OpenCode v1 ilustra por qué interesa contar
una llamada aunque entre dos repeticiones aparezca otra herramienta.
[Caso de llamadas alternas en OpenCode](https://github.com/anomalyco/opencode/issues/47759)

**Problema:** resultados grandes se reenvían en cada paso (o fallan sólo al
superar 1 MiB de retención) y los modelos repiten llamadas idénticas hasta
agotar `max_steps`. Harnesses actuales (DeepSeek harness, Codex, Claude Code,
OpenCode) truncan salidas y detectan bucles.

**Decisión:** dos capabilities opt-in sobre hooks existentes, sin cambiar el
loop. `Tool.OutputLimit` (`after_tool_execute`) recorta resultados exitosos a
cabeza/cola UTF-8 con aviso dentro de `max_bytes` (el hint de `on_truncate` se
recorta si hace falta); lo recortado es lo que ven requests posteriores,
historia y eventos. El outcome bruto se confirma antes de los hooks, así que el
registro de efecto persistido puede contener el original.
`Tool.RepeatGuard` (`before_model_request`) cuenta calls idénticas desde el
último mensaje de usuario y añade una nota sólo en la proyección (no en historia
ni eventos; el registro persistido de la request sí captura lo enviado),
reconstruida en la misma posición en cada request para no romper prefijos de
caché ni reasoning firmado. Nunca bloquea.

**Alternativas:** truncado obligatorio en el núcleo (cambia defaults); bloquear
repeticiones (ya cubierto por permisos/límites y puede romper polling legítimo).

**Verificación:** 7 tests de OutputLimit (cabeza/cola, UTF-8 en 9 combinaciones,
JSON estructurado, `on_truncate`, hint largo, filtros/estados, opciones) y 3 de RepeatGuard
(umbral, prefijo estable, reinicio por usuario, tools no vigiladas, opciones).

### 8.59. Trabajos en segundo plano (2026-11-17)

El almacén de Jobs valida las opciones de `start_link/1` antes de registrar
su nombre. Una errata en `max_running` activaba el valor por defecto y una
clave duplicada podía dejar en el almacén un valor distinto del validado.
El host debe pasar cada opción documentada una sola vez. Una clave desconocida
o repetida produce `ArgumentError` al arrancar.

Si dos claves de un mapa producen el mismo nombre JSON, un lector podía
descartar uno de los valores del resultado del job. La conversión a texto
detecta esa colisión y usa la representación Elixir acotada que ya se aplica
a los resultados no codificables. El trabajo completado conserva el estado
de éxito y se puede consultar por su identificador.

Un encoder puede insertar un fragmento ya codificado, incluso dentro de
una lista o un mapa. En Jobs, un fragmento con un byte inválido dejó
un trabajo terminado cuyo `job_status` fallaba al entregarlo al modelo.
Comprobar sólo UTF-8 también dejaría pasar objetos con dos claves
equivalentes. Se valida una vez la salida del encoder con el predicado que
ya usa `Tool.validate_result/2`, antes de recortarla. El parseo ocupa
tiempo y memoria transitorios en el proceso del trabajo y está sujeto a
sus plazos. El texto UTF-8 directo sigue su ruta habitual. Para un valor
que exceda el límite numérico del decodificador también se usa `inspect`.
Jido AI ofrece la consulta del resultado por ID. En ExAgent ese resultado
debe poder viajar además como texto al modelo y al Server.
[Jido.AI.Request](https://jido-ai.hexdocs.pm/Jido.AI.Request.html#get_result/2) ·
[Jason.Fragment](https://jason.hexdocs.pm/Jason.Fragment.html)

El 2026-11-19 se comprobó que un modelo Elixir podía emitir `:job_id` o
`:prompt` y pasar la validación, pero el callback de Jobs fallaba antes
de ejecutar el comando. Memoria también descartaba un `:command` válido.
Las herramientas propias de Jobs, memoria, búsqueda y consulta al asesor leen los argumentos
con claves JSON normalizadas. Dos claves que representan el mismo campo
se rechazan antes de ejecutar la operación. El callback de aplicación que
se pasa a `ExAgent.Jobs.background/2` sigue recibiendo el mapa original.

**Problema:** una tool o sub-agente largo bloquea el run hasta terminar y muere
por `tool_timeout`; el usuario no puede seguir conversando mientras tanto. Los
harnesses actuales (Claude Code, Codex, OpenCode, DeepSeek harness) ya lanzan
tareas y sub-agentes en segundo plano y avisan al terminar.

**Decisión:** `ExAgent.Jobs`, GenServer con su propio `Task.Supervisor`, fuera
del loop. Una tool envuelta (`background/2`, `agent_tool/1`) arranca un job y
devuelve `job_id` como outcome de la call; `tools/2` añade `job_status`,
`wait_job` (espera acotada, con timeout de tool propio) y `cancel_job`. Al
terminar, un `notify` opcional recibe el `Job` y una copia del contexto;
`notify_server/2` usa el `send_message/3` existente del Server, así el aviso es
un mensaje de usuario marcado como del runtime que abre un turno nuevo con la
cola y límites actuales (`max_pending`). Límites: jobs en ejecución
(`max_running`, `{:error, :busy}` visible al modelo), jobs terminados retenidos
(FIFO) y texto de resultado (cabeza/cola UTF-8 como `OutputLimit`). El
resultado se convierte a texto acotado dentro del proceso del job, así ningún
valor no codificable llega al store. Fallos, excepciones, salidas y timeouts se
reportan como estado del job; un sub-agente fallido reporta sólo la razón, no su
estado parcial. Cancelar no notifica, y tampoco se notifica un resultado que
`wait_job` ya entregó. El aviso al Server es un mensaje de usuario: la salida va
entre etiquetas `<job_output>` escapadas y marcada como datos, pero sigue siendo
contenido no confiable. `background/2` rechaza tools exclusivas y usa su
`timeout` como timeout del job.

El turno de `notify_server/2` usa el ID del trabajo como `request_id`. El
host puede reconocer sus eventos incluso si vence la espera por el acuse de
admisión. En ese caso el Server aún puede ejecutar el turno. Propagar el motivo
de salida de `GenServer.call` incluía el texto del aviso en el error devuelto
al host. La API devuelve `:delivery_unconfirmed` ante una salida y conserva
los rechazos explícitos de admisión. Reenviar el mismo aviso puede abrir otro turno.

Jobs limita el timeout del almacén y de cada trabajo a 4 294 967 295 ms. El
alta anterior podía arrancar el callback antes de que la VM rechazara un
temporizador fuera de rango en el proceso que guarda los trabajos. Una cota
común permite validar en el llamante y al construir las herramientas. Es el
máximo de [una espera de Erlang](https://www.erlang.org/doc/system/expressions.html#receive).
`wait/3` reserva 5 000 ms de ese margen para recibir la respuesta. Aunque la
VM admite algunos temporizadores de trabajo más largos, se eligió una sola
cota para este almacén volátil. Las aplicaciones con tiempos superiores deben
ajustar su configuración antes de actualizar.

**Límites explícitos:** volátil como la cola del Server; los permisos y
continuaciones ven el arranque, no los efectos posteriores; el job no hereda
deadline, límites de uso ni cancelación del run, y su uso de tokens no se suma.
Los handles de run del contexto copiado (p. ej. `execution_scope`) se cierran al
acabar el run.

**Alternativas:** jobs dentro del loop o del Server (acopla ciclos de vida y
persistencia); persistirlos (requiere un contrato de reanudación de efectos que
no existe hoy). Ambos se pueden añadir encima sin cambiar este contrato.

**Verificación:** 13 tests: espera/notificación/listado, fallo, excepción y
timeout, cancelación sin aviso y `not_found`, límites (busy, expulsión FIFO,
resultado ≤ límite y UTF-8 válido), tool en segundo plano + `wait_job` en un
run, sub-agente que avisa a un Server y abre un segundo turno, validación y
seis regresiones de la revisión (resultado no codificable sin tumbar el store,
`false`, sin aviso duplicado tras `wait_job`, segundos como float, timeout de la
tool y exclusivas, error de sub-agente sin conversación, etiquetas escapadas).
Live: DeepSeek V4.1 Flash y Sonnet 5.5 responden al momento y el aviso abre un
segundo turno con el resultado.

### 8.60. Búsqueda de tools diferidas (2026-11-17)

Una consulta con `read_file` y `write_file` en líneas separadas ofrecía
`read_write_file` antes que la segunda herramienta. Las comas y los espacios
en blanco delimitan ahora los nombres exactos. Tanto la búsqueda inicial
como la reconstrucción de resultados recortados usan esta regla.

Un modelo Elixir puede emitir la consulta con la clave `:query`. La
validación aceptaba esa forma pero la ejecución solo leía `"query"`.
La búsqueda y la recuperación desde un resultado recortado leen ahora la
misma clave en ambas representaciones. La presencia simultánea de ambas es
ambigua y se rechaza.

Al indexar el catálogo y al leer las consultas, la búsqueda separa la
sigla de la palabra siguiente en nombres como `DescribeDBInstances`.
Así `DB instances` distingue la operación de `ListInstances`. El mínimo
de dos mayúsculas en la sigla conserva términos como `OAuth` e `IPv6`.
La comparación de nombres exactos sigue usando el identificador original.

**Problema:** cada esquema de tool viaja en cada request. Con decenas de tools
MCP el coste por paso crece y la elección empeora. Anthropic (tool search),
OpenAI y Claude Code ya cargan tools bajo demanda.

**Decisión:** capability `ExAgent.Tool.Search` (`before_model_request`). Las
tools diferidas siguen en el inventario del agente (validación, permisos,
aprobaciones y continuaciones sin cambios), pero se retiran de
`function_tools` hasta que un resultado exitoso de `search_tools` las nombra.
Lo cargado se deriva de la historia, sin estado propio, así que sobrevive a
restore y a runs nuevos con `message_history`. Orden estable: tools normales en
su orden y después las cargadas en orden de carga, igual entre pasos y runs; la
lista sólo cambia cuando una búsqueda encuentra una tool nueva. Si otra
capability reescribe el resultado de la búsqueda (p. ej. `OutputLimit`), los
nombres se recalculan desde la consulta de la call, porque la búsqueda es
función pura de consulta y catálogo. Ranking local
por solapamiento de palabras (nombre ×3, descripción, plurales simples). Una
consulta con nombres exactos devuelve sólo esas tools. Si la búsqueda por
nombre y descripción queda vacía, se prueban los nombres de los argumentos
de primer nivel. Sólo cuando esos nombres tampoco coinciden se consultan
las descripciones de esas propiedades, con el mismo desempate por orden de
catálogo. Así `descend` descubre `directory_tree` mediante la descripción
de `depth` en Filesystem MCP. Mezclar las puntuaciones cambiaría resultados
existentes en consultas genéricas como `content`. El índice se construye
al crear la capacidad, sin recorrer subesquemas, referencias ni valores de
enumeraciones. Si tampoco hay coincidencias por argumentos, se listan hasta 200
nombres. La búsqueda de herramientas de Claude también admite consultas por
argumento. [Documentación de Claude](https://platform.claude.com/docs/en/agents-and-tools/tool-use/tool-search-tool)

Un Server vivo puede conservar el índice de cuatro campos de 2.3.0 al
cambiar el módulo. Al reconstruir una búsqueda recortada se añaden conjuntos
vacíos para los términos que faltan. Esto conserva los campos disponibles en
el índice y evita ejecutar de nuevo el callback antiguo o tokenizar todo el
catálogo en cada petición. La adaptación se podrá retirar cuando deje de
admitirse ese origen de actualización. El host debe reemplazar el callback
de búsqueda antes de purgar el código al que hace referencia.

**Alternativas:** búsqueda nativa del proveedor (no portable con stock
ReqLLM); embeddings (dependencia y coste); cargar por skill (`Skills.Gate`, que
no debe combinarse con esta capability sobre las mismas tools).

**Verificación:** 5 tests: ocultas hasta la búsqueda, orden estable dentro del
run y en un run nuevo sobre la historia, carga con el resultado recortado por
`OutputLimit` (regresión de la revisión), una tool no cargada no se ejecuta,
ranking (nombre, descripción, camelCase, plural, nombres exactos, sin
coincidencias) y validación de opciones. Live con 25 tools diferidas: DeepSeek
V4.1 Flash y Sonnet 5.5 buscan y usan las dos tools correctas; tokens de entrada
4.879 frente a 7.196 y 3.563 frente a 10.905 ofreciendo todo.

### 8.61. Validación de la respuesta final y revisor (2026-11-17)

Con `raise ExAgent.ModelRetry, message: "Use the current code"` una herramienta
fallaba al construir la excepción y el modelo perdía la oportunidad de corregir
el argumento. La excepción admite el campo `:message` textual y lo entrega al
mismo mecanismo de reintento que la forma con cadena. Esto conserva los límites
de cada herramienta o validador. Las demás excepciones mantienen su tratamiento.
Pydantic AI también usa una excepción explícita para devolver instrucciones de
corrección al modelo. [ModelRetry en Pydantic AI](https://ai.pydantic.dev/api/exceptions/#pydantic_ai.exceptions.ModelRetry)

**Problema:** el loop sólo validaba la forma de la salida (esquema Ecto o JSON).
No había forma de rechazar una respuesta con forma válida pero incompleta,
insegura o que no cumple un criterio, ni de pedir al modelo que siga. Frameworks
actuales lo ofrecen: Pydantic AI (`output_validator`, `RefineOutput`), OpenAI
Agents SDK (`before_complete`), Vercel (steering tras la respuesta final). Las
aprobaciones revisadas por modelo (OpenAI automatic review, Anthropic `auto`,
Pydantic Approval Reviewer) reducen la fatiga de aprobar a mano.

**Decisión:** opción `:output_validators` del agente: funciones
`fn output, ctx -> ...` que corren en orden tras la validación de esquema en los
tres caminos de salida (texto, nativo y tool de salida). `{:retry, msg}` o
`ExAgent.ModelRetry` reutilizan el camino de reintento existente (mismo
presupuesto `:output_retries`, mismos registros de continuación; en la tool de
salida el reintento lleva el `tool_call_id`); `{:error, r}` falla con
`{:output_validation_failed, r}`; `{:ok, v}` reemplaza la salida. Un resume no
re-valida una salida ya aceptada. `ExAgent.Judge` construye sobre ello: un
validador que pide PASS/FAIL a otro modelo con una transcripción de texto
acotada (sin datos de replay de proveedor) y un callback `:approve`
ALLOW/DENY/ASK con escalado opcional. Dentro de un run el revisor usa
`run_child/4` y comparte uso, límites y deadline; el aprobador no recibe
contexto y su uso es aparte.

**Alternativas:** capability nueva `before_complete` (duplica el camino de
reintento y el contrato de hooks); salida estructurada para el veredicto
(requiere perfil de tools en el revisor; una línea de texto funciona con
cualquier modelo y un formato inválido se trata explícitamente).

**Impacto:** campo nuevo `output_validators: []` en `%ExAgent{}`; sin cambio de
defaults ni de formatos persistidos. Tras los validadores se comprueban de nuevo
deadline, límites y cancelación del run. En composiciones durables (frame 10/11)
la salida de texto o nativa no persiste una resolución propia, así que con
validadores el run falla con `{:unsupported,
:output_validators_without_output_tool}`; la salida tipada sí los admite.

### 8.62. Asesor durante la tarea (2026-11-17)

**Problema:** un modelo rápido y barato a veces necesita el criterio de uno más
capaz sólo en momentos puntuales. Anthropic (advisor tool), Google ADK
(`ModelConsultTool`) y Pydantic (Advisor) lo ofrecen.

**Decisión:** `ExAgent.Tool.Advisor.new/1` devuelve una tool normal: envía la
pregunta y una transcripción acotada (último mensaje del usuario y entradas
recientes, sin reasoning firmado) al modelo asesor, sin tools. Usa `run_child/4`
cuando hay ámbito de run; con continuación persistida corre aparte y devuelve
su uso en el resultado de la tool. `max_uses` acota las consultas por mensaje
de usuario. El constructor rechaza claves desconocidas o repetidas porque una
errata o la concatenación de dos límites podía disparar consultas adicionales. Si el
asesor falla, la tool devuelve un aviso normal y el agente sigue solo (un
`{:error, _}` de tool terminaría el run); los límites del run lo paran en su
siguiente comprobación.

**Revisión independiente:** 7 defectos confirmados y corregidos con regresión:
parser de veredictos que leía «Allow? No: DENY» como ALLOW y «Pass-fail: FAIL»
como PASS (ahora la etiqueta debe ser un token exacto; un formato inválido se
pregunta otra vez); validadores de texto que en composiciones durables fallaban
o perdían la salida reemplazada (rechazo explícito); respuestas aceptadas sin
revisar al agotarse límites o deadline del run (nunca se aceptan y el scope se
comprueba tras validar); transcripción que perdía la tarea actual en
conversaciones de varios turnos (se fija el último mensaje del usuario); calls
paralelas del asesor que superaban `max_uses`; salida tipada rechazada descrita
como no ejecutada; revisor construido en cada revisión.

En los revisores de salida y evaluación se admite un cierre Markdown de
backtick o de uno o dos guiones bajos tras PASS y FAIL. Con un FAIL en código
en línea, dos respuestas idénticas del revisor antes agotaban el reintento
de formato y `on_error: :accept` dejaba pasar la respuesta. El validador
ahora entrega el motivo del rechazo en la primera revisión. Las etiquetas
de aprobación conservan su regla de delimitación.

`Judge.output_validator/1` valida las claves al construirse. Una errata en
`:on_error` o dos valores para esa clave podían activar `:accept` cuando el
host exigía `:fail`. El constructor rechaza la configuración ambigua y el host
puede combinar sus opciones con `Keyword.merge(defaults, overrides)`.

**Verificación (8.61–8.62):** 19 tests: reintento de texto con feedback, orden y
reemplazo, error y reintentos agotados, `ModelRetry` y excepción, salida tipada
por tool de salida, validación de opciones, revisor que devuelve feedback y
acepta la revisión, fallo del revisor (`:accept`/`:fail`), aprobador
ALLOW/DENY/ASK en un run con permisos, parser de veredictos, asesor con límite
de usos y uso agregado, transcripción acotada. Live (OpenRouter, céntimos):
DeepSeek V4.1 Flash revisado por sí mismo con el criterio «en español» corrige
su respuesta en inglés tras el FAIL; el aprobador permite `/tmp/notes.txt` y
deniega `/etc/motd`; Flash consulta a Sonnet 5.5 como asesor y el uso se agrega.

### 8.63. Contenido no textual en resultados MCP (2026-11-17)

En las llamadas directas a `Client.call_tool/3`, las claves `:label` y
`"label"` de un mismo mapa producían dos miembros JSON con el mismo nombre.
Un servidor podía leer solo uno. Stdio y HTTP usan la comprobación de
claves de Jason al codificar el mensaje, antes del envío. Un llamante
afectado debe elegir un único valor para ese nombre. Las claves átomo y
cadena con nombres distintos pueden convivir en los argumentos.

Actualización del 2026-11-19. En stdio, un servidor que omitía `content`
podía devolver todo el sobre, incluido `_meta`, como texto de la herramienta.
Ahora se exige una lista en `content` y un booleano en `isError` si está
presente. Una respuesta mal formada produce `:invalid_tool_result`. El
servidor que solo entrega un objeto estructurado puede enviar `content: []`
junto a `structuredContent` para que el modelo reciba el objeto como JSON.
Cuando la lista de bloques está vacía y `structuredContent` contiene una
lista, un escalar o `null`, ambos transportes devuelven `:invalid_tool_result`.
Omitir ese campo permite un resultado vacío, y los bloques presentes
siguen teniendo precedencia.
El error describe la respuesta recibida. La herramienta remota ya pudo
haber ejecutado la operación. [Esquema MCP de CallToolResult](https://github.com/modelcontextprotocol/modelcontextprotocol/blob/main/schema/2025-06-18/schema.ts#L770-L795).

**Problema:** servidores MCP habituales (navegador, capturas, ficheros)
devuelven bloques `image`, `audio`, `resource` o `resource_link`. Por stdio el
bloque entero, base64 incluido, se insertaba como texto (`inspect`) y llenaba el
contexto; por HTTP la llamada fallaba con `:unsupported_tool_content` aunque el
efecto remoto ya hubiese ocurrido, así que el modelo no sabía qué había pasado.

**Decisión:** los resultados de tool de ExAgent son texto; cada bloque no
textual se convierte en un aviso explícito con tipo, MIME, tamaño aproximado o
URI (no se descarta en silencio, que era el motivo de la regla anterior). Los
recursos embebidos de texto aportan su texto y `structuredContent` se usa si no
hay bloques. Mismo mapeo en stdio y HTTP; HTTP sigue rechazando bloques mal
formados. Paginación de `tools/list` por HTTP sigue rechazada (sin cambios).

**Alternativas:** resultados multimodales hacia el modelo (requiere soporte de
imágenes en resultados de tool en ReqLLM y en cada proveedor; aplazado).

**Verificación:** test de protocolo con los seis tipos de bloque sin payload
base64 en el texto, `structuredContent`, y test HTTP con imagen aceptada y
bloque mal formado rechazado; 117 tests MCP pasan.

### 8.64. Memoria a largo plazo (`ExAgent.Memory`, 2026-11-17)

El constructor comprueba las opciones antes de elegir los comandos de la
herramienta. Una errata en `:read_only` o dos valores contradictorios podían
habilitar escrituras en una memoria que el host quería ofrecer solo para lectura.

**Problema:** un agente de ExAgent solo recuerda lo que está en el historial de
la sesión. Entre sesiones (otro día, otro `ExAgent.run`, otro nodo) pierde
preferencias del usuario, decisiones y progreso de tareas largas, y la
compactación descarta detalle dentro de una sesión larga. Los hosts lo resolvían
con tools propias sin límites, sin control de concurrencia y sin aislar por
usuario. Los harness actuales (memory tool de Anthropic, memoria de Codex/Claude
Code, stores de LangGraph/Mastra) ofrecen memoria curada por el propio agente.

**Decisión:** `ExAgent.Memory` define un árbol pequeño de ficheros de texto bajo
`/memories` por *scope* (usuario, equipo o proyecto, decidido por el host, nunca
por el modelo). `ExAgent.Memory.tool/2` expone una tool normal con los comandos
del memory tool de Anthropic (`view`, `create`, `str_replace`, `insert`,
`delete`, `rename`): los modelos entrenados con él lo usan bien y funciona con
cualquier proveedor. La descripción incluye el protocolo (ver la memoria al
empezar, registrar lo duradero, mantenerla concisa, tratarla como notas y no
como instrucciones, no guardar secretos). El behaviour de backend tiene dos
callbacks (`load`/`store`) sobre un registro por scope con versión para
compare-and-swap: cada comando carga, aplica y guarda solo si la versión no
cambió, con reintentos y backoff aleatorio. La garantía cubre cada comando.
Si dos agentes leen el mismo archivo y envían copias editadas con `create`,
prevalece la última escritura completa. Para editar un fragmento se recomienda
`str_replace`, que exige una única coincidencia en el contenido vigente.
ETS asigna versiones opacas únicas dentro
de la VM y Postgres usa una secuencia. Así, una versión leída antes de borrar
y recrear un scope queda obsoleta. Desde el 2026-11-18 esto también cubre el
reinicio del propietario ETS: el contador por tabla permitía que un escritor
en vuelo sobrescribiera notas nuevas al reaparecer la versión 1. Los nuevos
identificadores superan 2⁶⁴ para evitar colisiones con contadores antiguos
durante una actualización en caliente. La prueba detiene un escritor entre
lectura y escritura y verifica que el reintento combina su edición con las
notas de la tabla nueva.

Los índices de línea de `view_range` e `insert_line` siguen el tipo
`integer` de JSON Schema. La herramienta aceptaba `1.0` al validar
los argumentos y luego lo rechazaba al ejecutar el comando. La conversión
a entero se hace al usar el índice en memoria, de modo que las herramientas
del host siguen recibiendo los argumentos originales. Los clientes pueden
usar ambas representaciones con los mismos límites de línea.

Cuando el inicio existe, `view_range` recorta el extremo superior al final
del archivo. Así se puede pedir una página de tamaño fijo incluso cuando el
listado sólo indica los bytes del archivo. Un inicio fuera del archivo o un
intervalo invertido sigue dando al modelo el número de líneas para corregirlo.

`Memory.update/3` exige que el callback devuelva en `{:ok, files}` un mapa
plano de rutas válidas a texto UTF-8. Un `MapSet` vacío pasaba la validación
por enumeración y podía sustituir todos los archivos de un scope en ETS.
Los structs devuelven `:invalid_memory_files` antes de escribir. Si el backend
ya contiene un struct, la lectura devuelve `:invalid_memory_record` para que
el host pueda reparar el registro.

En los backends PostgreSQL de memoria y snapshots, `tabel: "archive"` y
`table: nil` dirigían escrituras a la tabla predeterminada. Si se repetía
`:table`, la primera aparición elegía el destino. Se admite el Repo solo,
`{Repo, []}` o un único `table:` con un identificador válido. Una opción
desconocida o ambigua se rechaza antes de consultar el Repo. Esto permite
detectar también una variable de entorno ausente antes de modificar datos.

Backends: `ExAgent.Memory.ETS` (la aplicación arranca una tabla por
defecto, atajo `:ets`) y `ExAgent.Memory.Postgres` (repo del host, sentencias
condicionales únicas, `migrate/2`). Límites por defecto 32 KB por fichero,
128 KB y 100 ficheros por scope; un scope ya por encima del límite admite
ediciones que no crecen. Rutas normalizadas a NFC y validadas (sin `..`, `.`,
ocultos, caracteres de control o invisibles, `<>"`, profundidad ≤ 8, ≤ 255
bytes); un fichero no puede ser a la vez directorio. La tool es `:exclusive` si
puede escribir, para que las ediciones de una respuesta se apliquen en orden. `read_only: true` ofrece solo `view`. Los
errores de comando y un backend caído se devuelven al modelo como texto
`Error: …` (un `{:error, _}` de tool terminaría el run); solo un scope que no
se puede resolver, fallo del host, termina el run. Una sustitución ambigua
indica el total exacto y las líneas de las primeras diez coincidencias.
Así, una lista repetitiva deja pistas para corregir el comando sin añadir al
historial cientos de números ni recalcular la línea de cada coincidencia.
`preload/3` renderiza la
memoria (ficheros completos dentro de un presupuesto, el resto listado) para las
instrucciones y ahorra las vueltas de `view`. API de host: `files/2`,
`update/3` (valida rutas) y `clear/2`. Telemetría
`[:exagent, :memory, :command]` con estado `:ok | :rejected | :busy |
:unavailable`, sin scope ni contenido.

**Alternativas:** reutilizar `ExAgent.Store` (sus registros son snapshots de
agente/sesión con semántica de continuación; ampliar `kind` obligaría a todos los
stores existentes); un fichero por clave con callbacks de lista/lectura/escritura
(rename y borrado de directorios no serían atómicos); tool nativa del proveedor
(solo Anthropic, y ReqLLM no expone tools de servidor); memoria semántica con
embeddings (útil para corpus grandes, pero requiere un proveedor de embeddings y
otro contrato; se puede añadir como backend o tool aparte).

**Impacto:** aditivo. La aplicación arranca un proceso más (`ExAgent.Memory.ETS`).
Las ediciones de memoria son efectos fuera del run: no se deshacen si el run
falla. La memoria persiste texto escrito por el modelo, posiblemente tras leer
contenido no fiable; la mitigación es el scope estrecho, `read_only`, límites,
el aviso en la descripción y la API de host para inspeccionar o borrar.

**Revisión independiente:** 10 hallazgos corregidos con regresión: `old_str`
vacío que tumbaba el run; nombre de comando vía `String.to_existing_atom`;
ediciones paralelas de una respuesta fuera de orden (ahora `:exclusive`);
salidas (`exit`) del backend y registros mal formados que escapaban del aviso
«no disponible»; colisión fichero/directorio aceptada por `update/3`; mensaje de
excepción del scope que podía citar `ctx.deps`; fichero sobredimensionado que no
se podía reducir; configuración de backend inválida detectada solo al usarla
(callback opcional `validate/1`); texto de `preload` que podía cerrar el marco
`<memory>` y listado fuera del presupuesto; nombres sin normalizar Unicode o con
separadores invisibles. Un hallazgo sobre el asesor se resolvió documentando que
los fallos cuentan en `max_uses` y sumando su uso parcial.

**Verificación:** 23 tests de memoria (comandos, errores, confinamiento de
rutas, límites, solo lectura, scopes, concurrencia sin pérdidas, CAS sin ABA,
API de host, preload, telemetría, agente que recuerda entre runs y las 9
regresiones) y 3 contra Postgres real (contenedor temporal): CAS, borrado,
versiones no reutilizadas, concurrencia y tablas propias. En vivo (OpenRouter,
céntimos): DeepSeek V4.1 Flash y Sonnet 5.5 ven la memoria, guardan las
preferencias del usuario en la primera sesión y las usan en la segunda; con
`preload` Flash pasa de 3 llamadas a 1 y de ~3.000 a ~2.100 tokens de entrada.

### 8.65. Paginación de `tools/list` en MCP (2026-11-17)

El 2026-11-19 se reprodujo una pérdida de herramientas por stdio. Si la
segunda página omitía `tools`, el cliente daba por terminado el catálogo
y entregaba solo la primera. Ahora todas las páginas deben incluir una
lista en `tools`. Una página mal formada produce `:invalid_tools`, y una
lista vacía con cursor permite continuar hasta la siguiente página.
Los servidores que antes omitían el campo pueden enviar `"tools": []`.

**Problema:** servidores MCP con catálogos grandes (GitHub, plataformas SaaS,
agregadores) paginan `tools/list` con `nextCursor`. Por HTTP ExAgent devolvía
`{:error, :pagination_unsupported}` y el servidor no se podía usar; por stdio se
ignoraba el cursor y el agente recibía solo la primera página sin aviso.

**Decisión:** `MCP.Client.tools/1` pide páginas sucesivas con `cursor` hasta que
no hay `nextCursor`, como máximo 32. Nombres duplicados entre páginas, cursor
repetido, cursor no textual o más de `:max_tools` en el catálogo completo (HTTP)
devuelven error, nunca un catálogo truncado. Cada página es una petición normal
con su timeout; el estado del cliente no cambia. Con catálogos grandes,
`Tool.Search` (8.60) evita ofrecerlo todo al modelo.

**Alternativas:** paginar dentro del GenServer (más estado y otra fuente de
carreras entre llamadas concurrentes a `tools/1`); mantener el rechazo (deja
fuera servidores conformes con la especificación).

**Impacto:** el error `:pagination_unsupported` desaparece; un servidor
paginado ahora funciona por HTTP y devuelve el catálogo completo por stdio. La
respuesta interna del GenServer a `{:tools, cursor}` es privada.

**Verificación:** tests stdio (tres páginas en orden con sus cursores; duplicado
entre páginas, bucle de cursor, páginas sin fin y cursor no textual) y HTTP
(catálogo en dos páginas dentro de `max_tools` y rechazo cuando el total lo
supera aunque cada página quepa); 110 tests MCP pasan.

### 8.66. Evaluaciones de calidad (`ExAgent.Eval`, 2026-11-17)

**Problema:** los tests con `Models.Test` prueban la integración, pero no dicen
si un cambio de prompt, modelo o tools hace que el agente responda mejor o peor.
Sin una forma estándar de medirlo, cada equipo escribía bucles ad hoc sin
concurrencia acotada, sin repeticiones ni comparación. Pydantic Evals, OpenAI
Evals, LangSmith y Jido ofrecen evaluación como parte del framework.

**Decisión:** `ExAgent.Eval.run/3` ejecuta un agente (o una función
`fn input, run_opts -> ... end`) sobre `Eval.Case` con concurrencia, timeout por
run y repeticiones; los evaluadores (`Eval.evaluator/3`: función con nombre que
devuelve booleano, puntuación 0–1, `{score, reason}` o `:skip`, con umbral)
puntúan cada run. Incluidos: `equals`, `contains`, `matches`, `tool_called`
(trayectoria) y `judge` (modelo revisor PASS/FAIL que ve la transcripción
acotada del run, resultados de tools incluidos, y trata `:expected` como
contenido clave). Un run que falla, lanza o agota el tiempo no puntúa y no pasa;
un evaluador que lanza puntúa 0. `Eval.Report` resume tasa de aprobados, por
evaluador y por caso, latencia p50/p95, tokens, peticiones y coste (solo si
todos los runs lo conocen), `format/1` para consola/CI y `compare/2` para listar
regresiones entre dos informes.

En un lote con dos llamadas a la misma herramienta, dos comprobaciones
independientes de argumentos y éxito aprobaban incluso cuando había tenido
éxito la otra llamada. La opción `:status` de `tool_called/2` empareja por
nombre e ID dentro de cada respuesta del modelo. Jido AI también identifica
los resultados de herramienta por nombre e ID en el contexto de mensajes.
En ExAgent se puede hacer la comprobación sobre el historial guardado sin
ejecutar un juez ni pedir a cada aplicación que reconstruya los lotes.
El primer retorno o mensaje de reintento consume la llamada. Un ID ambiguo
en un lote evaluado impide puntuar con ese filtro. Para confirmar una
escritura externa sigue haciendo falta evidencia de la aplicación.
[Resultados de herramienta en Jido AI](https://jido-ai.hexdocs.pm/Jido.AI.Context.html#append_tool_result/5)

El constructor del juez comprueba las claves antes de elegir el modelo y
el presupuesto de transcripción. En un caso local, una errata hizo que un
fragmento de la salida de herramienta llegara al revisor pese al límite
pretendido. Se reutiliza la validación de opciones de Eval. Dar prioridad a
la última clave duplicada seguiría ocultando una selección ambigua de modelo.
La misma comprobación en `matches/2` evita asignar una nota a un nombre de
métrica distinto del previsto. Pydantic Evals también configura de forma
explícita los datos que recibe su juez mediante campos como `include_input`.
[LLMJudge de Pydantic Evals](https://github.com/pydantic/pydantic-ai/blob/main/pydantic_evals/pydantic_evals/evaluators/common.py)

Los tres constructores de revisores comparten la lectura del modelo y del
criterio o política. Al faltar una opción, el `KeyError` de `Keyword.fetch!`
retenía la lista completa en `term`. La clave de ReqLLM quedaba dentro
de la excepción incluso cuando `Inspect` la ocultaba en el mensaje. Ahora
el constructor genera el `KeyError` con la clave ausente. Los consumidores
pueden seguir identificándola mediante `key`.
[Campos públicos de KeyError](https://hexdocs.pm/elixir/KeyError.html)

Un grader que lanza y una respuesta incorrecta podían dejar exactamente
la misma nota y el mismo motivo. La CI aceptaba ambas ejecuciones aun
exigiendo cobertura completa del criterio. Eval marca el fallo al producirse
y cuenta los errores por nombre de evaluador. Conserva el cero que entra en
la media y en el denominador histórico. Así una aplicación puede exigir
disponibilidad del grader sin cambiar su umbral de calidad. Un lote de
evaluación vencido marca cada nota descartada. Los informes antiguos siguen
siendo legibles, sin reconstruir esa clasificación a partir de texto libre.
Pydantic Evals también distingue los fallos del evaluador en sus informes.
[Reporting de Pydantic Evals](https://pydantic.dev/docs/ai/api/pydantic_evals/reporting/)

Una errata como `evaluator:` podía ejecutar el target y aprobar el caso sin
puntuarlo. Eval valida las claves de la suite antes de iniciar los casos y
rechaza opciones desconocidas o duplicadas con `ArgumentError`. Las opciones
propias del target se pasan en `:run_opts`. El constructor de casos aplica la
misma comprobación: ignorar una errata en `:expected` hacía que `equals` se
omitiera y que otro criterio pudiera aprobar la respuesta incorrecta.

En `Eval.tool_called/2`, escribir `time: 0` en vez de `times: 0` hacía aprobar
precisamente la llamada que el criterio debía detectar. El constructor comprueba
las claves, el recuento y la aridad del filtro antes de ejecutar los casos.
Un aviso permitiría que CI siguiera publicando ese aprobado.

`Eval.equals/1` y `Eval.contains/1` validan también sus opciones al construirse.
Exigen booleanos en `:trim` y `:case_sensitive`. Con `trim: "false"` se
eliminaban los espacios y una respuesta distinta podía obtener la puntuación máxima.

En los criterios personalizados, `Eval.evaluator/3` admite un solo `:threshold`
opcional. Concatenar dos valores podía aprobar una respuesta con el primero
aunque el host hubiera elegido un segundo umbral más exigente. El constructor
rechaza la ambigüedad y el host puede resolver la precedencia con `Keyword.merge/2`.

Los dos plazos de Eval aceptan duraciones enteras de 1 a 4 294 967 295 ms.
Antes, un plazo de evaluación imposible de programar podía terminar el
proceso después de ejecutar todos los casos. Una cota fija permite validar
ambos plazos al admitir la suite y coincide con la que Jobs ofrece al host.

Al reproducir un caso desde JSON, una llamada real podía desaparecer tanto
del contador de herramientas como del prompt del juez.
Ambos evaluadores aplican la comprobación estructural del codec a la lista que
reciben. El host restaura el historial persistido con `Message.from_json/1`.
Omitir `:messages` permite pedir al juez que valore sólo la respuesta.

En los targets función, la puntuación de una respuesta y la disponibilidad de
sus métricas son independientes. Un `usage: :unknown` abortaba el informe al
consultar sus tokens y un contador negativo restaba uso de otros casos. La
proyección conserva cada contador entero no negativo y cada coste numérico
no negativo, incluidos los ceros de un resultado parcial. Las métricas
inválidas quedan ausentes. Así se pueden seguir puntuando respuestas válidas
con los evaluadores existentes. Para incluir valores en los subtotales, el
adaptador debe entregar las métricas en sus tipos numéricos.

Eval conserva `cost_cents` para el total y `known_cost_cents` para la parte
tasada. Por ejemplo, al faltar los tokens de entrada de una segunda petición,
el runtime conservaba el coste de la primera y el informe lo descartaba. La
proyección usa el total disponible o el subtotal parcial de la contabilidad
del run, sin volver a invocar el estimador. Los consumidores que exigen un
total completo pueden seguir consultando `cost_cents`.

**Alternativas:** integrarlo en ExUnit (mezcla tests deterministas con medidas
estadísticas y llamadas de pago); un servicio externo de trazas/evals (útil, pero
no sustituye a medir en local o en CI sin dependencias).

**Impacto:** aditivo, sin cambios de contratos existentes. Las evaluaciones
llaman a modelos reales y cuestan dinero; el uso del revisor no entra en el
informe.

**Revisión independiente:** 12 hallazgos corregidos con tests de regresión. Los
graves: un evaluador lento descartaba un run ya terminado (ahora corren en una
fase aparte con su propio `:evaluator_timeout`); los runs fallidos perdían el uso
gastado (se conserva el parcial de `RunError`); una función objetivo que
devolvía un mapa mínimo, salía o lanzaba un `throw` rompía la evaluación; y el
prompt del revisor podía crecer sin límite con la tarea, el contenido clave o
una imagen en base64 (cada campo va acotado y los adjuntos se muestran como
`[image]`/`[file …]`). Los menores: nombres de caso duplicados, opciones
inválidas validadas al empezar, `contains` con lista vacía o números,
argumentos de tools en JSON textual, `compare/2` con casos añadidos y
eliminados, y coste `nil` salvo que todos los runs lo conozcan.

**Verificación:** 14 tests de `ExAgent.Eval`. En vivo (OpenRouter, céntimos),
DeepSeek V4.1 Flash y Sonnet 5.5 sobre los mismos casos con tool de consulta:
el primer revisor marcaba como inventados datos que venían de la tool; tras
darle la transcripción, ambos pasan el 100 %, con p95 de 9,5 s frente a 2,5 s y
6,8k frente a 8,8k tokens. Un control negativo que responde datos falsos saca
0 %.

## 9. Estado actual y no-goals

**Hecho (núcleo funcional):** loop, backend ReqLLM stock cualificado, Model custom/Test,
deftool, output estructurado Ecto, streaming lazy, capabilities, UsageLimits,
telemetría, serialización de history.

**No-goals explícitos (al inicio):**
- No motor de graphs/FSM genérico tipo pydantic-graph.
- No MCP server propio (sí client en fases tardías).
- No A2A entre nodos distribuidos hasta que Store Postgres lo habilite.
- No RAG/embeddings/vectores dentro del core (vivirá como capability opcional).
- No persistir credenciales, pids, refs ni captures de funciones en Store.

Ver la [hoja de ruta vigente](../development/roadmap.md) para las próximas unidades
y [estado](../status.md) para la última aceptación. Los números de tests de las
decisiones anteriores son evidencia de su fecha, no nuevos resultados.
