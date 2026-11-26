defmodule ExAgent.Conversations.Registry do
  @moduledoc stability: :stable
  @moduledoc """
  The registry behind `ExAgent.Conversations`: where a conversation's owner is
  named and found.

  **Stability — Stable.**

  `registry: :local` (the default, `scope/0` `:node`) names owners in a
  partitioned `Registry` on this node. `registry: :global` names them with
  `:global` across the connected cluster (`scope/0` `:cluster`). A host
  adapter is `{module, opts}` implementing these callbacks; `opts` reach
  `child_specs/2` only.

  A registry is best effort: during a netsplit each side can activate the same
  conversation. Only the Store arbitrates, so a `:cluster` registry requires
  Server options with `:continuation` and a Store whose
  `ExAgent.Store.capabilities/1` is `%{continuation: :atomic, durability:
  :durable}`; `ExAgent.Conversations.ensure/3` raises `ArgumentError`
  otherwise. With them, at most one owner confirms each turn: the other one
  gets `:superseded` before any model or tool IO and stops.

  When a partition heals, `:global` keeps the owner on the node whose name
  sorts first and tells the other one, which cancels its queued requests and
  stops with `{:shutdown, :superseded}` once it has no run in progress (after
  finishing the current one). `ExAgent.Conversations.call/4` then retries
  against the owner that was kept.
  """

  @type key :: ExAgent.Conversations.key()

  @doc "Children started under the Conversations supervisor, before its owners."
  @callback child_specs(name :: atom(), opts :: keyword()) :: [Supervisor.child_spec()]

  @doc "The `:via` name an owner registers with."
  @callback via(name :: atom(), key()) :: {:via, module(), term()}

  @doc """
  Find the registered owner, local or remote, or return `nil`.
  With a finite timeout, `ExAgent.Conversations.ensure/3` and
  `ExAgent.Conversations.call/4` can run a host adapter's lookup in a separate
  process that is stopped at the deadline.
  """
  @callback whereis(name :: atom(), key()) :: pid() | nil

  @doc "`:node` for a registry local to each node, `:cluster` for one shared by connected nodes."
  @callback scope() :: :node | :cluster
end

defmodule ExAgent.Conversations.LocalRegistry do
  @moduledoc false
  # registry: :local. The Conversations supervisor already runs the
  # partitioned Registry that holds its configuration; owners register there.
  @behaviour ExAgent.Conversations.Registry

  @impl true
  def child_specs(_name, _opts), do: []

  @impl true
  def via(name, key), do: {:via, Registry, {ExAgent.Conversations.registry_name(name), key}}

  @impl true
  def whereis(name, key) do
    # whereis_name/1, unlike lookup/2, skips an owner that already exited.
    case Registry.whereis_name({ExAgent.Conversations.registry_name(name), key}) do
      pid when is_pid(pid) -> pid
      :undefined -> nil
    end
  end

  @impl true
  def scope, do: :node
end

defmodule ExAgent.Conversations.GlobalRegistry do
  @moduledoc false
  # registry: :global. Also the :via module: :global.register_name/3 with a
  # resolve function that keeps one owner after a netsplit heals and tells the
  # other instead of killing it mid-turn.
  @behaviour ExAgent.Conversations.Registry

  @impl true
  def child_specs(_name, _opts), do: []

  @impl true
  def via(name, key), do: {:via, __MODULE__, {name, key}}

  @impl true
  def whereis(name, key) do
    case whereis_name({name, key}) do
      pid when is_pid(pid) -> pid
      :undefined -> nil
    end
  end

  @impl true
  def scope, do: :cluster

  @doc false
  def register_name({name, key}, pid),
    do: :global.register_name(global_name(name, key), pid, &__MODULE__.resolve/3)

  @doc false
  def unregister_name({name, key}), do: :global.unregister_name(global_name(name, key))

  @doc false
  def whereis_name({name, key}), do: :global.whereis_name(global_name(name, key))

  @doc false
  def send({name, key} = via_name, message) do
    case whereis_name(via_name) do
      pid when is_pid(pid) ->
        Kernel.send(pid, message)
        pid

      :undefined ->
        exit({:badarg, {{name, key}, message}})
    end
  end

  @doc false
  # Called by :global on one node when two partitions registered the same
  # name. It keeps the owner on the node whose name sorts first; the other one
  # is told, not killed, so it can finish a turn whose effects may already
  # have happened. No Store IO here: the Store arbitrates the next turn.
  def resolve(_global_name, pid1, pid2) do
    {kept, other} =
      if {node(pid1), pid1} <= {node(pid2), pid2}, do: {pid1, pid2}, else: {pid2, pid1}

    Kernel.send(other, {:exagent_conversation_superseded, kept})
    kept
  end

  defp global_name(name, key), do: {ExAgent.Conversations, name, key}
end
