# F5 — Toolsets componibles (propuesta de diseño)

Base: `main` tras K4. Hacer **antes del freeze y después de K6**: ambos tocan
`ExecutionScope.authorize/3`, `Permissions` y el fingerprint persistido. Depende de K3 (`Tool`
cerrado) y K4 (inventario estricto). Investigación: `pydantic-ai.md` 5, `elixir-ecosystem.md`.

## 1. Problema y objetivo

- **Los conjuntos son listas planas sin álgebra.** `use ExAgent.Tools` (`tools.ex:214-220`) y
  `MCP.Client.tools/1` (`mcp/client.ex:307-308`) devuelven `[Tool.t()]`. Dos servidores MCP con
  una tool `search` chocan en `Run.Capabilities.inventory!/2` (`run/capabilities.ex:24-44`) con un
  `ArgumentError` que no dice qué nombre ni cómo salir (`:66-72`); `mcp.md` no trata prefijos ni
  duplicados. Lo único disponible es `Enum.map(tools, &%{&1 | name: "gh_" <> &1.name})`.
- **Renombrar MCP a mano funciona pero no se persiste bien.** `to_tool/3` captura el nombre remoto
  en el closure (`mcp/protocol.ex:184-195`), así que la llamada sigue llegando al remoto correcto;
  pero el descriptor de binding v1 tiene claves exactas y no nombra la tool remota
  (`mcp/binding.ex:7-35,66-80`). Hoy da igual porque local = remoto; con rename, una continuation
  no sabe a qué tool remota apuntaba un nombre local.
- **La aprobación solo depende del nombre.** Reglas glob, gana la última (`permissions.ex:6,85-92`);
  `ExecutionScope.decision/2` y `authorize/3` deciden por `tool_call.tool_name`
  (`execution_scope.ex:225-280`). Si se renombra, cambia qué reglas casan: `{"delete_*", :ask}` deja
  de cubrir `gh_delete_repo` y la tool **escapa a la aprobación** sin aviso. No hay forma de decir
  "este conjunto pide aprobación" de manera que viaje con la tool.
- **`kind: :unapproved` es una trampa.** Está en el tipo (`tool.ex:48`, `message.ex:623`) y en la
  validación persistida (`continuation/request_data.ex:60`), pero ningún código de `lib/` lo trata
  y `Tool.new/1` no valida `kind` (`tool.ex:210-215`): quien lo use con la semántica de Pydantic AI
  obtiene una tool que no pide aprobación. K3 aplazó retirarlo a 3.x (`K3-tools.md:255`; auditoría
  `02-tools-output.md:158`).
- **Filtrar** solo existe como `Tool.Selection` para opciones de capabilities
  (`tool/selection.ex`; `tool/repeat_guard.ex:61`, `tool/output_limit.ex:65`).

**Objetivo.** Funciones puras para prefijar, renombrar, filtrar y exigir aprobación sobre cualquier
lista de tools (propias, de capabilities o MCP); que la aprobación viaje con la tool, que el
renombrado quede en el fingerprint persistido y que un typo o una colisión nunca pase en silencio.

**Prioridad.** Es la propuesta más barata de F (≈ 1 unidad) y la más contractual: añade un campo a
`Tool`, cambia el suelo de `authorize`, el fingerprint y el binding MCP persistidos, y retira
`:unapproved`. Todo eso es rotura 3.0; las cuatro funciones en sí serían aditivas, pero sin el
resto renombrar MCP o exigir aprobación no es seguro. **Recomiendo hacerla entera en 3.0.**

## 2. Diseño propuesto

### 2.1 API pública

```elixir
# ExAgent.Toolset — funciones puras sobre [Tool.t()]; sin struct, proceso ni behaviour
@type selection :: [String.t()] | {:except, [String.t()]} | (ExAgent.Tool.t() -> boolean())
@spec prefix([Tool.t()], String.t()) :: [Tool.t()]
@spec rename([Tool.t()], %{String.t() => String.t()}) :: [Tool.t()]     # actual => nuevo
@spec filter([Tool.t()], selection()) :: [Tool.t()]                     # conservar
@spec require_approval([Tool.t()], :all | selection()) :: [Tool.t()]
# ExAgent.Tool: campo nuevo requires_approval: boolean() (por defecto false)
```

```elixir
{:ok, gh} = ExAgent.MCP.Client.tools(github)
{:ok, jira} = ExAgent.MCP.Client.tools(jira)

tools =
  (gh |> Toolset.filter({:except, ["delete_repo"]}) |> Toolset.prefix("gh_")) ++
    (jira |> Toolset.prefix("jira_") |> Toolset.require_approval(["jira_create_issue"])) ++
    MyApp.Tools.tools()

agent = ExAgent.new(model: model, tools: tools)
ExAgent.run(agent, prompt, permissions: perms, approve: &MyApp.Approvals.ask/1)
```

### 2.2 Semántica

- **Nombres actuales.** Cada función recibe nombres del conjunto *tal como llega* (en el ejemplo,
  `require_approval` va después de `prefix`, así que usa `jira_create_issue`).
- **`prefix/2`** concatena literalmente (`"gh_" <> name`); no inserta separador (Pydantic añade
  `_`): lo que se ve es lo que el modelo recibe.
- **`rename/2`** va de nombre actual a nuevo; los no mencionados se conservan. Una clave que no
  existe es `ArgumentError`: un typo no se ignora.
- **`filter/2`** con lista conserva, con `{:except, …}` quita; nombres desconocidos son error. El
  predicado no comprueba existencia: sirve para catálogos MCP que cambian.
- **`require_approval/2`** pone `requires_approval: true` en la selección (`:all` por defecto).
  Nombres desconocidos son error, porque un typo dejaría una tool fuera de aprobación. Es
  **monótono**: no hay función inversa ni `rename`/`prefix` lo borra; relajarlo exige construir la
  tool de nuevo.
- **Validación de lo producido.** Cada nombre nuevo cumple `^[A-Za-z_][A-Za-z0-9_-]{0,63}$`, un
  patrón conservador válido en los proveedores principales; también `prefix`. No puede producir
  `final_result` (tool de salida interna, `run/output.ex:13`). Los nombres de capabilities
  (`load_skill`, `read_skill_file`, `search_tools`) siguen chocando en `inventory!` al hacer
  `ExAgent.new/1`. Dos tools con el mismo nombre en el resultado, o una `kind: :output` en la
  entrada, son `ArgumentError`.
- **Errores que nombran tools.** La política de `Options` no muestra valores; los nombres de tool son
  identificadores que ya ve el modelo, no datos, así que los errores de `Toolset` los citan. El
  `duplicate!` del inventario añade la pista "use `ExAgent.Toolset.prefix/2`" y también el nombre.
- **Inmutable y en construcción.** Se aplica una vez, al montar la lista; no hay envoltorios que se
  reevalúen en cada paso (Pydantic) ni defaults compartidos mutables (su bug #12617). La selección
  por paso sigue siendo `before_model_request` (`model_request.ex:13-19`): puede quitar o reordenar
  tools del inventario, nunca añadir.

### 2.3 Aprobación que viaja con la tool

- **Campo.** `%Tool{requires_approval: false}`; `Tool.new/1` exige booleano. Un predicado sobre
  argumentos (el `approval_required(ctx, def, args)` de Pydantic) queda para 3.x.
- **Suelo, no regla.** `authorize/3` y `decision/2` toman como decisión efectiva la más restrictiva
  entre las reglas de cada política por nombre final (como hoy, `execution_scope.ex:225-238`) y
  `:ask` si la tool lo exige. `{"*", :allow}` ya no puede borrarlo; `:deny` sigue ganando. `:ask` se
  resuelve como hoy y como define K6: callback síncrono `approve`, pausa duradera con
  `ApprovalRequest` (que en K6 lleva `definition`), y ninguno de los dos → deny
  (`permissions.ex:105-114`). Sin `Permissions` la tool ya no es `:allow` implícito
  (`execution_scope.ex:266`): falla cerrada. `authorize` necesita recibir la tool, no solo la
  llamada (cambio interno).
- **Fingerprint.** `fingerprint_data/1` (`continuation/frame.ex:2125-2139`) añade
  `"requires_approval": true` solo si es true: los hashes existentes no cambian (compatibilidad
  direccional, como K6) y `descriptor?/2` (`continuation/request_data.ex:52-68`) acepta la clave
  opcional. Cambiar el flag entre pausa y reanudación hace fallar el hash →
  `:continuation_tools_changed` (`frame.ex:2259-2267`): no se reanuda bajo otra política.
- **Retirar `:unapproved`** en la misma unidad (un concepto, una unidad): sale del tipo `kind`;
  `Tool.new/1` valida `kind` y rechaza `:unapproved` con la pista `requires_approval: true`. El lector
  persistido sigue aceptando `"unapproved"`, así un registro antiguo decodifica y falla
  `:continuation_tools_changed`, no "registro inválido". No se reutiliza `:unapproved` para esto:
  capabilities, Search y Jobs exigen `kind: :function` (`run/capabilities.ex:83`,
  `tool/search.ex:90`, `jobs.ex:311`) y una tool de capability no podría pedir aprobación.
- **Reglas por nombre final.** `Permissions`, `RepeatGuard`/`OutputLimit` (`tools:`), `Search`,
  `Eval.tool_called` y eventos/OTel (`gen_ai.tool.name`) ven el nombre final. Se documenta:
  componer cambia lo que casan las reglas; para "todo este servidor pide aprobación" se usa
  `require_approval/2`, no un glob.

### 2.4 Renombrado, continuations y MCP

- **Tools función.** El fingerprint ya incluye `definition/1` con el nombre (`tool.ex:195-201`) y la
  restauración busca por nombre persistido y compara el hash (`frame.ex:2251-2267`). Reanudar exige
  reaplicar la misma composición; si no, `:continuation_tools_changed`. El descriptor de delegación
  no lleva nombre (`continuation/delegation.ex:13-29`): renombrar un subagente es seguro.
- **MCP.** El binding v1 gana la clave opcional `"remote_name"` (cadena de 1 a 128 bytes), presente
  solo si difiere del nombre local. `prefix`/`rename` la fijan en el primer renombrado (el nombre
  anterior *es* el remoto) y la conservan en los siguientes. Un MCP sin renombrar tiene el mismo
  fingerprint que hoy; uno renombrado liga la identidad remota, así que cambiar el mapeo entre
  pausa y reanudación falla cerrado aunque dos tools remotas compartan definición. `:unbound` sigue
  igual (sin continuation, `frame.ex:2142`). Un binding de otro adaptador → `ArgumentError` (hoy solo
  existe MCP). `Binding.valid?/1` (`mcp/binding.ex:66-80`) acepta la clave.
- **Duplicados entre servidores.** No hace falta `merge`: la lista se concatena e `inventory!` ya
  falla con el nombre y la pista. Un auto-prefijo ante colisión se rechaza (§3).

### 2.5 Dependencias, paquete y contrato

En `exagent`, sin dependencias. **Contrato:** las cuatro funciones y sus errores, el campo
`requires_approval` y su semántica de suelo, la clave `requires_approval` del descriptor
persistido, `remote_name` en el binding MCP v1 (sin subir `binding_version`: es opcional y
direccional), el patrón de nombres producidos y la retirada de `:unapproved`. **No contrato:** el
texto de los errores y el orden interno de validación. Entradas en design §5 y §10, §12 y changelog.

## 3. Alternativas descartadas

- **Toolsets de Pydantic AI** (`AbstractToolset`, `.prefixed`, `.filtered(ctx, def)`, `.renamed`
  nuevo→original, `.prepared`, `.approval_required(ctx, def, args)`, evaluados en cada paso). Se toma
  el vocabulario y la aprobación como propiedad del conjunto; se descarta el objeto dinámico: K4 ya
  rechazó `tools/2` por run, el inventario se resuelve en `ExAgent.new/1` y lo dinámico por paso es
  `before_model_request`. La investigación proponía además un behaviour `ExAgent.Toolset`
  (`pydantic-ai.md` 5): duplicaría `Capability.tools/1`.
- **Prefijo en el cliente MCP** (`tool_prefix=` de Pydantic `MCPServer`, `tool_name_prefix` de
  langchain-mcp-adapters, `prefixToolNameWithServerName` en JS): solo vale para MCP y crea una
  segunda forma. Azúcar 3.x que llama a `Toolset.prefix/2`.
- **Auto-prefijo o "último gana" ante colisión:** cambia nombres que ve el modelo sin que nadie lo
  pida; un error explícito es mejor.
- **Reglas por linaje** (que `Permissions` case también con el nombre original): ambiguo con
  `{"*", :deny}` + `{"gh_*", :allow}` y obliga a todo consumidor de nombres a ver dos.
- **Reutilizar `kind: :unapproved`:** ver §2.3.
- **Elixir:** `langchain_mcp` (`Adapter.to_functions(adapter, only:, except:)`) filtra sin prefijo;
  Ash AI nombra cada tool explícitamente por acción; Sagents decide HITL por nombre (`interrupt_on`),
  así que renombrar también escapa allí; Jido identifica acciones por módulo.

## 4. Plan por cortes

Cada corte deja `EXAGENT_OFFLINE=1 MIX_ENV=test mix test` en verde.

**T1 — `requires_approval` y retirada de `:unapproved`** (tras K6). Tests: (a) `{"*", :allow}` +
tool con el flag y sin `approve` → denegada y el efecto no se ejecuta; (b) con continuation → pausa
con `ApprovalRequest`; (c) el hash de una tool sin flag es igual al de hoy (golden), y cambiar el
flag entre pausa y reanudación → `:continuation_tools_changed`; (d) `Tool.new(kind: :unapproved)` →
`ArgumentError`.
**T2 — `ExAgent.Toolset`.** Tests: (a) un nombre desconocido en `rename`/`filter`/`require_approval`
→ `ArgumentError` que lo nombra; (b) colisión producida o `final_result` → error; (c) `prefix`
conserva `requires_approval` y la tool MCP prefijada llama al nombre remoto (transporte de test).
**T3 — `remote_name` en el binding MCP.** Tests: (a) fingerprint MCP sin renombrar = golden actual;
(b) pausa con `gh_search` y reanudación con el mapeo cambiado a otra tool remota de definición
idéntica → `:continuation_tools_changed`; (c) misma composición → reanuda y llama a `search`.
**T4 — Docs.** design §5, §10 y §12; `tools-and-output.md` (inventario, `:274-275`) y `mcp.md`
(sección nueva "Combinar servidores", con el riesgo de las reglas por nombre); changelog con la
migración de `:unapproved` y del suelo de aprobación.

**Cierre del criterio F5:** T2+T3 entregan `prefix/2`, `filter/2`, `rename/2` y
`require_approval/2`, que resuelven los duplicados MCP; T1 es la condición de seguridad y va
primero. Si K6 se retrasa, T2 (pura) puede adelantarse sin `require_approval`; T1 y T3 no.
**3.x:** predicado de aprobación por argumentos, aprobación por anotaciones MCP (`destructiveHint`;
hoy el protocolo no las conserva), `tool_prefix:` en el cliente, `exagent.tool.remote_name` en OTel,
validar el patrón de nombre en `Tool.new/1`.

## 5. Riesgos y preguntas abiertas

1. **¿Suelo o regla?** Si `Permissions` pudiera rebajar `requires_approval`, `{"*", :allow}` lo
   anularía en silencio. Recomiendo suelo; quien quiera relajarlo reconstruye la tool.
2. **El flag en el fingerprint impide reanudar tras cambiar la política.** Es fallar cerrado y lo
   recomiendo. Alternativa: dejarlo fuera y volver a autorizar las llamadas sin decidir al reanudar;
   solo si K6 ya reautoriza en restore (pregunta para K6).
3. **Sin `Permissions`, una tool marcada ahora se deniega** si no hay `approve` ni continuation.
   Es el efecto buscado; el changelog lo pone en la migración.
4. **Nombres en los mensajes de error frente a la política de `Options`.** Recomiendo citarlos
   (identificadores visibles para el modelo); los argumentos y valores nunca.
5. **Patrón de nombres.** Recomiendo validar solo lo que produce `Toolset` en 3.0; endurecer
   `Tool.new/1` rompería tools existentes que el proveedor ya acepta.
6. **Separador de `prefix`.** Recomiendo literal; con `_` implícito, `prefix("gh_")` daría `gh__x`.
7. **Dependencias.** K6: `authorize`, `ApprovalRequest.definition` y semántica de reanudación (T1
   después de K6). K5: eventos y `gen_ai.tool.name` con el nombre final, sin campo nuevo en 3.0.
   K7: el patrón es una constante portable, no un campo del perfil. K8: los pasos usan el
   inventario de cada agente; sin impacto.

## Decisiones del coordinador (2026-11-24)

- F5 entra entera antes del congelado, después de unir K6.
- Se retira `kind: :unapproved` en 3.0 (adelanta lo que K3 dejó para 3.x): ningún código lo usa y
  una tool así no pide aprobación, así que es un hueco de autoridad, no una función.
- `requires_approval` es un suelo que `Permissions` no puede rebajar (ni `{"*", :allow}`).
- Cambiar el flag entre la pausa y la reanudación falla cerrado (entra en la huella cuando es
  true), coherente con `:continuation_tools_changed`; K6 no vuelve a autorizar en silencio.
- Los errores de tools pueden citar nombres de tools (son identificadores del desarrollador); nunca
  args, resultados ni valores de opciones.
