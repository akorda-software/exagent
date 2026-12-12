defmodule ExAgent.Test.ConversationCluster do
  @moduledoc false
  # F3.4 fixture: conversations owned through a cluster registry. Everything a
  # peer runs is here (compiled, so other nodes can load it), and every
  # observation stays on the node where it happened, read with :peer.call.
  alias ExAgent.{Conversations, Event, PubSub, Server, Tool}

  defmodule RemoteStore do
    @moduledoc false
    # The ETS Store of another node, reached through :erpc. It declares
    # durable continuations: the store node outlives the conversation owners.
    @behaviour ExAgent.Store
    @ets ExAgent.Store.ETS

    @impl true
    def capabilities({node, table, _gate}), do: capabilities({node, table})

    def capabilities({node, table}),
      do: %{remote(node, :capabilities, [table]) | durability: :durable}

    @impl true
    def save_agent_snapshot({node, table}, snapshot),
      do: remote(node, :save_agent_snapshot, [table, snapshot])

    @impl true
    def load_agent_snapshot({node, table, _gate}, id), do: load_agent_snapshot({node, table}, id)

    def load_agent_snapshot({node, table}, id),
      do: remote(node, :load_agent_snapshot, [table, id])

    @impl true
    def list_agent_snapshots({node, table}), do: remote(node, :list_agent_snapshots, [table])

    @impl true
    def delete_agent_snapshot({node, table}, id),
      do: remote(node, :delete_agent_snapshot, [table, id])

    @impl true
    def save_session_snapshot({node, table}, snapshot),
      do: remote(node, :save_session_snapshot, [table, snapshot])

    @impl true
    def load_session_snapshot({node, table}, id),
      do: remote(node, :load_session_snapshot, [table, id])

    @impl true
    def delete_session_snapshot({node, table}, id),
      do: remote(node, :delete_session_snapshot, [table, id])

    @impl true
    def load_record({node, table, gate}, key) do
      send(gate, {:restoring, self()})

      receive do
        :restore -> load_record({node, table}, key)
      end
    end

    def load_record({node, table}, key), do: remote(node, :load_record, [table, key])

    @impl true
    def transition({node, table}, key, expected, command),
      do: remote(node, :transition, [table, key, expected, command])

    @impl true
    def scan_records({node, table}, namespace, query),
      do: remote(node, :scan_records, [table, namespace, query])

    defp remote(node, fun, args), do: :erpc.call(node, @ets, fun, args, 10_000)
  end

  defmodule Model do
    @moduledoc false
    # Calls the "effect" tool, then answers. Counts each request and waits
    # while this node's gate is closed.
    @behaviour ExAgent.Model
    alias ExAgent.Message.{Part, Request, Response, Usage}
    defstruct []

    @impl true
    def model_name(_), do: "test"
    @impl true
    def system(_), do: "test"
    @impl true
    def profile(_), do: %ExAgent.ModelProfile{supports_tools: true}
    @impl true
    def validate_resume(_, _, _, _), do: :ok

    @impl true
    def request(model, messages, _settings, _params) do
      ExAgent.Test.ConversationCluster.await_gate()
      ExAgent.Test.ConversationCluster.count(:model)

      parts =
        case List.last(messages) do
          %Request{parts: parts} ->
            if Enum.any?(parts, &match?(%Part.ToolReturn{}, &1)),
              do: [%Part.Text{content: "done"}],
              else: [%Part.ToolCall{tool_name: "effect", tool_call_id: "call", args: %{}}]

          _ ->
            [%Part.Text{content: "done"}]
        end

      {:ok,
       %Response{
         finish_reason:
           if(Enum.any?(parts, &is_struct(&1, ExAgent.Message.Part.ToolCall)),
             do: :tool_calls,
             else: :stop
           ),
         parts: parts,
         usage: %Usage{input_tokens: 3, output_tokens: 2}
       }, model}
    end
  end

  @slots %{model: 1, effect: 2, gate: 3}

  @doc "Reset this node's counters and open its gate."
  def setup_node do
    :persistent_term.put({__MODULE__, :counters}, :atomics.new(map_size(@slots), []))
    :ok
  end

  def count(slot), do: :atomics.add(counters(), @slots[slot], 1)
  def counted(slot), do: :atomics.get(counters(), @slots[slot])
  def close_gate, do: :atomics.put(counters(), @slots.gate, 1)
  def open_gate, do: :atomics.put(counters(), @slots.gate, 0)

  def await_gate(tries \\ 1_000) do
    cond do
      :atomics.get(counters(), @slots.gate) == 0 -> :ok
      tries == 0 -> raise "gate never opened"
      true -> Process.sleep(10) && await_gate(tries - 1)
    end
  end

  defp counters, do: :persistent_term.get({__MODULE__, :counters})

  @doc "Conversations :server factory: a durable continuation Server on `store`."
  def server_options(_key, store, continuation \\ true) do
    tool =
      Tool.new(
        name: "effect",
        parameters_json_schema: %{"type" => "object"},
        call: &__MODULE__.effect/2
      )

    [
      agent: ExAgent.new(model: %Model{}, tools: [tool]),
      store: store,
      pubsub: :local
    ] ++ if(continuation, do: [continuation: continuation()], else: [])
  end

  def continuation,
    do: %{
      durability: :durable,
      lease_ms: 60_000,
      expires_at: nil,
      deadline_at: nil,
      active_time_limit_ms: 30_000,
      definition: %{"id" => "cluster-agent", "version" => "1"},
      policy: %{"id" => "policy", "version" => "1"},
      model_ref: %{"id" => "test", "version" => "1"},
      model_codec: %{dump: fn _ -> {:ok, %{}} end, load: fn m, _ -> {:ok, m} end}
    }

  # This agent and its codec cross nodes. External captures work when only
  # the test coordinator has been instrumented by :cover.
  def effect(_, _) do
    count(:effect)
    {:ok, "saved"}
  end

  def dump_index(model), do: {:ok, %{"index" => model.index}}
  def load_index(model, %{"index" => index}), do: {:ok, %{model | index: index}}

  def argument_continuation(store) do
    Map.merge(continuation(), %{
      id: "argument-run",
      store: store,
      model_codec: %{
        dump: &__MODULE__.dump_index/1,
        load: &__MODULE__.load_index/2
      }
    })
  end

  def authorize_review(actor, :approve, _), do: {:ok, actor}

  def run_with_permissions(agent, opts, rules) do
    permissions = ExAgent.Permissions.new!(rules: rules)
    ExAgent.run(agent, "review", [permissions: permissions] ++ opts)
  end

  @doc "Start Conversations under a holder process that outlives the caller."
  def start_conversations(name, store, opts \\ []) do
    parent = self()

    holder =
      spawn(fn ->
        result =
          [name: name, server: {__MODULE__, :server_options, [store]}, partitions: 1]
          |> Keyword.merge(opts)
          |> Conversations.start_link()

        send(parent, {:started, self(), result})
        receive do: (:stop -> :ok)
      end)

    receive do
      {:started, ^holder, result} -> result
    after
      10_000 -> {:error, :timeout}
    end
  end

  def restoration_gate do
    spawn(fn ->
      receive do
        {:restoring, owner} ->
          receive do
            {:await, pid} -> send(pid, {:restoring, owner})
          end
      end
    end)
  end

  def await_restoring(gate) do
    send(gate, {:await, self()})

    receive do
      {:restoring, pid} -> pid
    after
      5_000 -> :timeout
    end
  end

  def unexpected_factory(_key) do
    :persistent_term.put({__MODULE__, :unexpected_factory}, true)
    raise "a registered owner already exists"
  end

  def unexpected_factory?, do: :persistent_term.get({__MODULE__, :unexpected_factory}, false)

  @doc "The distinct replies of `count` concurrent ensure/3 calls."
  def ensure_many(name, key, count) do
    1..count
    |> Task.async_stream(fn _ -> Conversations.ensure(name, key) end, max_concurrency: count)
    |> Enum.map(fn {:ok, reply} -> reply end)
    |> Enum.uniq()
  end

  def read_health(pid), do: Server.health(pid, timeout: 1)

  @doc "A chat through Conversations.call/4."
  def chat(name, key, prompt),
    do: Conversations.call(name, key, &Server.chat(&1, prompt), timeout: 10_000)

  @doc "Run chat/3 in the background; read its reply with result/1."
  def async_chat(name, key, prompt) do
    spawn(fn -> :persistent_term.put({__MODULE__, :result, prompt}, chat(name, key, prompt)) end)

    :ok
  end

  def result(prompt), do: :persistent_term.get({__MODULE__, :result, prompt}, :pending)

  @doc "Record the conversation's events on this node; read them with events/0."
  def record_events({namespace, id}) do
    parent = self()

    pid =
      spawn(fn ->
        :ok = PubSub.subscribe({ExAgent.PubSub.Local, []}, Event.agent_topic(id, namespace))
        send(parent, :recording)
        record([])
      end)

    # One recorder per node: a new one replaces the previous recording.
    with old when is_pid(old) <- Process.whereis(__MODULE__.Recorder) do
      ref = Process.monitor(old)
      Process.exit(old, :kill)
      receive do: ({:DOWN, ^ref, _, _, _} -> :ok)
    end

    Process.register(pid, __MODULE__.Recorder)
    receive do: (:recording -> :ok)
  end

  def events do
    send(__MODULE__.Recorder, {:events, self()})
    receive do: ({:recorded, events} -> events)
  end

  defp record(events) do
    receive do
      {:exagent_event, event} ->
        record([event | events])

      {:events, from} ->
        send(from, {:recorded, Enum.reverse(events)})
        record(events)
    end
  end

  @doc "Keep the exit reason of `pid`; read it with down/1."
  def watch(pid) do
    spawn(fn ->
      ref = Process.monitor(pid)

      receive do: ({:DOWN, ^ref, :process, _, reason} ->
                     :persistent_term.put({__MODULE__, :down, pid}, reason))
    end)

    :ok
  end

  def down(pid), do: :persistent_term.get({__MODULE__, :down, pid}, :alive)

  @doc "The user prompts of a Server's history, in order."
  def prompts(server) do
    {:ok, messages} = Server.history(server)

    for %ExAgent.Message.Request{parts: parts} <- messages,
        %ExAgent.Message.Part.User{content: content} <- parts,
        do: content
  end
end
