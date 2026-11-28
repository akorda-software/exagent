# Soak de ExAgent

`bin/check --chaos-long` añade el soak de 20 minutos. Se puede ejecutar la
misma fase por separado. El arnés necesita un caché Hex preparado con el lock de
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
  1 MiB por minuto por serie. Con la concurrencia fija, la pendiente admite
  un escalón de varios MiB por calentamiento de un peer y detecta retención
  sostenida de decenas de MiB durante el perfil corto. El informe incluye
  también los otros tipos de memoria, el censo de procesos y el de tablas ETS.
- La carga debe alcanzar el 90 % de los casos previstos de cada clase y
  ejecutar las cinco combinaciones de fallo. El drenaje comprueba los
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
  el arnés concilia mediante la lectura del libro. El diario queda en
  `:ready` y el worker generado cancela la entrega con
  `:checkpoint_pending` si el dueño conserva su checkpoint local
  pendiente. El libro deja el fallo de cierre junto a la evidencia del
  único efecto. La duración diagnóstica es inferior a la que necesita el
  gate de pendientes de recursos.
