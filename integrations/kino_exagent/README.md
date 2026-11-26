# KinoExAgent

Candidate Livebook integration for the ExAgent checkout. From the notebook
setup cell, install the package using the checkout path on the Livebook runtime.

```elixir
checkout = System.fetch_env!("EXAGENT_PATH")
Mix.install(
  [{:kino_exagent, path: Path.join([checkout, "integrations", "kino_exagent"])}],
  config: [req_llm: [load_dotenv: false]]
)
```

Evaluate an `ExAgent.Result`, `ExAgent.Message.Response` or `ExAgent.Event`
in a cell to render it. `KinoExAgent.view/1` returns a view for composition.
Results show accepted output on success. The response renderer shows the
answer of the supplied raw model response. Events use ExAgent's
content-free projection.

This cell starts a conversation for exploring the widget offline.

```elixir
agent = ExAgent.new(model: %ExAgent.Models.Test{label: "Notebook"})
{:ok, owner} = ExAgent.Server.start_link(agent: agent, agent_id: "notebook")
KinoExAgent.chat(owner)
```

Pass an already authorized Server PID with its event buffer enabled. All
collaborators in the notebook can see the conversation and submit turns with
the same host privileges, including any `:deps` passed to `chat/2`.
Use a notebook whose collaborators share that scope. The widget displays
up to 40 recent visible rows and previews allowed by the core chat reducer.
It submits one turn at a time and surfaces a lost admission reply by request
ID. Use the Server or continuation API to make approval decisions. After the
owner exits, open the authorized owner and re-evaluate the widget cell.

The widget uses [Kino controls](https://kino.hexdocs.pm/Kino.Control.html)
and a [cell-owned process](https://kino.hexdocs.pm/Kino.html#start_child/1).
Run the tests from this directory with the checkout's supported Mix tooling.

```sh
mix deps.get
EXAGENT_OFFLINE=1 mix test --warnings-as-errors
```
