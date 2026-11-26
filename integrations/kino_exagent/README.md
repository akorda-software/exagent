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

### Connect to a conversation in a cluster

Run the notebook with an ExAgent build matching the release. Its
distributed Erlang node needs compatible node names and access to a
trusted member of the cluster. Provide the distribution cookie through
a Livebook secret available only to authorized operators. For a standalone
runtime with the setup cell above, connect before resolving the owner.

```elixir
entry_node = :"chat-a@chat.internal"
cookie = System.fetch_env!("LB_CHAT_CLUSTER_COOKIE") |> String.to_atom()
true = Node.set_cookie(entry_node, cookie)
true = Node.connect(entry_node)

{:ok, owner} =
  :erpc.call(entry_node, MyApp.InternalChat, :authorized_owner, [conversation_id])

KinoExAgent.chat(owner)
```

`MyApp.InternalChat.authorized_owner/1` is a host function. It checks the
operator's access to the conversation, derives its namespace and resolves
the current Server through the cluster's Conversations manager. The PID
may live on another member. The notebook runtime needs a distribution
connection to that member as well. Pass trusted `:deps` when the tools
require them. After a deploy or owner change, resolve the PID again and
re-evaluate the cell. Update the notebook's ExAgent build if the release
changed its version. [Livebook runtimes](https://livebook.hexdocs.pm/runtime.html)

The widget uses [Kino controls](https://kino.hexdocs.pm/Kino.Control.html)
and a [cell-owned process](https://kino.hexdocs.pm/Kino.html#start_child/1).
Run the tests from this directory with the checkout's supported Mix tooling.

```sh
mix deps.get
EXAGENT_OFFLINE=1 mix test --warnings-as-errors
```
