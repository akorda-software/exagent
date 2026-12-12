# Soak de ExAgent

`bin/check --chaos-long` comprueba el arnés con `unittest` antes de ejecutar
el soak de 20 minutos. Se pueden ejecutar ambas fases por separado.
El arnés necesita un caché Hex preparado con el lock de
`test/fixtures/phx_skeleton`, Elixir y PostgreSQL nativo. Respeta el perfil
local de tooling de `bin/check`.

```sh
bin/soak --short --seed 41008 --pg-bin /ruta/a/postgresql/bin
bin/soak --hours 6 --seed 41009 --pg-port 55806 --pg-bin /ruta/a/postgresql/bin
python3 -m unittest discover -s test/support/soak
```

El arnés copia las fuentes a `/var/tmp`, ejecuta los generadores de chat,
agente de fondo y bandeja y arranca tres VMs con cuatro schedulers cada una.
Las VMs comparten un Store PostgreSQL por socket Unix privado, una cola Oban y
el registro global de conversaciones. Usa `Models.Test` y autoriza las
decisiones de la bandeja con un segundo usuario sintético. Las llamadas entran
por los contextos y el worker generados.

Cada cuatro segundos entra un chat, una aprobación raíz, una aprobación
delegada Frame3 o un job en rotación. La semilla ordena los casos y los
fallos y elige la decisión y la espera del revisor, entre dos y seis segundos.
La muerte programada de un dueño o VM espera a que el callback llegue al
libro, antes del efecto o después de escribir y antes de devolver el acuse.
En el corte PostgreSQL el arnés libera el acuse del efecto mientras la base
permanece apagada. Los demás casos siguen entrando durante la inyección.
Un bloqueo local del controlador ordena la caída de una VM o de PostgreSQL
respecto del intervalo entre la admisión de un turno y la lectura de su
primer registro C7. En chat se comprueba el `run_id` del recibo. En jobs,
la primera entrega de Oban debe haber creado el registro del ID admitido.
La inyección suelta el bloqueo en cuanto cae el servicio. Las revisiones y
los efectos continúan en paralelo. El informe exige un registro inicial
único por turno y relaciona la revisión de cada job con su registro y su
ejecución. Los contadores son `started_conversations` y `started_jobs`.

Un recibo de admisión puede sobrevivir a la pérdida del dueño sin que
se haya creado ese registro. En
[`ServerAdmissionTest`](../../exagent/server_admission_test.exs) el Store
confirma el alta y pierde la respuesta. En ETS y PostgreSQL el siguiente
dueño recupera el recibo, rechaza cambiar la entrada y deja el modelo sin
ejecutar.

En [DurableJobsTest](../../exagent/durable_jobs_test.exs) el trabajador
muere mientras serializa el modelo antes del primer checkpoint. Oban
puede volver a entregar el ID. Al vencer la reserva, el estado del job
es `:recovery_required` y C7 sigue sin registro. Se verifica la retirada
explícita de ese inicio y la ausencia de efectos.

Al empezar, un job adicional pierde el acuse de su primera llamada al
modelo. Con semilla par cae PostgreSQL y con semilla impar se detiene el
nodo. A los 40 segundos se interrumpe una revisión de chat por la otra vía.
La rotación de tráfico y los cinco fallos periódicos mantienen su calendario.
El recuperador de chat del ensayo usa `model: :leave` para que el controlador
pueda conciliar el resultado. La política de cancelación predeterminada
sigue vigente en las aplicaciones generadas. El controlador conserva
durante cinco minutos las respuestas
de `Models.Test` y el índice siguiente del script, identificados por
`run_id` y `model_request_id` del evento de intento. El libro registra
esas identidades y la huella de cada respuesta. Si una ejecución queda
incierta, `Continuation.reconcile_model/5` requiere la respuesta observada
para esa petición exacta. La conciliación usa el catálogo de la hoja y
despierta el worker correspondiente. El auditor rechaza respuestas
duplicadas, huellas distintas y conciliaciones sin evidencia previa.
Cada interrupción programada exige conciliar la respuesta que quedó en
espera, aunque se hayan confirmado otras peticiones del mismo turno.

La caída de un nodo también puede interrumpir otro job después de su
escritura confirmada y antes de recibir la respuesta del modelo que la
sigue. En este caso `ledger.open_job_models` conserva la referencia entre
los resultados inciertos. El auditor exige la identidad del job y del
registro revisado, una versión posterior del registro, la primera respuesta,
una sola escritura con su clave y la caída del mismo nodo después de
escribir. El job debe seguir en `:recovery_required` y la petición final
sin respuesta. Una respuesta tardía o un borrado hacen fallar el ensayo. No se
repite la petición ni se concilia con la respuesta de otra llamada.

El libro se sincroniza a disco desde un proceso fuera de las VMs y del
PostgreSQL sometido a fallos. Registra planes, revisiones, invocaciones y
efectos por referencia sintética y clave C7. La conciliación sólo consulta
el libro. Una revisión prevista que queda sin confirmación falla el gate
de carga. El auditor exige el efecto tras una aprobación confirmada.
Ese efecto puede faltar si C7 conserva una escritura
incierta con la misma clave y el libro registra su revisión. Una escritura
duplicada por referencia o un reingreso al callback falla el gate aunque
cambie la clave. Las decisiones denegadas deben producir cero efectos.

La retención llama a `Retention.erase/3` un minuto después del cierre
confirmado, con una caducidad de lápidas de 45 segundos y los jobs asociados.
El Pruner de Oban retira entregas terminales de más de 60 segundos. Las
incertidumbres abiertas quedan disponibles en el diario. El informe cuenta
todas las filas físicamente presentes y muestra además las lápidas de
conversación, las vencidas y las admisiones de job podadas.

## Criterios del gate

- Una muestra por minuto, con al menos el 80 % de muestras útiles en SQL y en
  cada plaza de VM tras cuatro minutos de calentamiento. Se guardan los huecos
  durante un corte.
- Se ajusta una recta a los recuentos exactos de cada tabla. El máximo es
  3 filas por minuto por tabla, una quinta parte del ritmo de 15 casos por
  minuto. En los 16 minutos medidos del perfil corto permite una deriva de
  48 filas, superior a una ventana ordinaria de retención y al desfase del
  Pruner. Los bytes SQL incluyen índices y espacio reservado por PostgreSQL.
- Se ajusta una recta a la memoria total, de procesos, de binarios y de ETS
  por VM entre reinicios, con un mínimo de seis muestras. El máximo es
  1 MiB por minuto por serie. Cada VM carga los módulos de ExAgent y de
  la aplicación generada antes de aceptar tráfico. Así, una VM de reemplazo
  puede dar su primera muestra antes de atender un turno sin que la carga
  inicial de esos módulos aparezca como crecimiento durante el ensayo.
  La precarga aumenta la memoria inicial del host de prueba. Se mantienen
  la primera muestra tras cada reinicio y todos los bytes de código en
  el total. El informe incluye el desglose por tipo de memoria, el censo
  de procesos y el de tablas ETS. Los cuatro minutos de calentamiento se
  aplican una sola vez al inicio del ensayo.
- La carga debe alcanzar el 90 % de los casos previstos de cada clase,
  ejecutar las cinco combinaciones periódicas y recuperar la respuesta
  inicial del modelo en ambos casos dirigidos. El drenaje comprueba los
  cierres y las confirmaciones de retención.

`summary.json` queda en un directorio con fecha UTC y semilla junto al
libro `effects.ndjson`, a `samples.ndjson`, a los logs y al manifiesto de
fuentes. Use `--artifacts` para elegir un destino persistente para una
ejecución en segundo plano. Tanto un fallo de una fase como un exceso de
pendiente producen salida no cero y dejan el resumen disponible.

## Reproducciones focales

- `MIX_ENV=test mix run test/support/soak/retention_repro.exs`, con
  `ExAgent.TestRepo` apuntando a un PostgreSQL privado, guarda y borra tres
  snapshots con TTL de 10 ms. Tras 100 ms lee tres filas con tres lápidas
  vencidas en la tabla de prueba y luego elimina la tabla.
- `bin/soak --minutes 4 --seed 41008` alcanza el corte PostgreSQL
  `41008/fault-2`. El callback escribe una vez y devuelve el acuse con
  PostgreSQL apagado. Tras recuperar la base, C7 marca el efecto incierto y
  el arnés concilia mediante la lectura del libro. Si el dueño conserva
  un checkpoint pendiente, el worker generado pospone la entrega y
  vuelve a consultar. El auditor exige un único efecto y el cierre.
  La duración diagnóstica es inferior a la que necesita el gate de
  pendientes de recursos.
