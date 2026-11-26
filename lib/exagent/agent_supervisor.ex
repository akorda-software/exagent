defmodule ExAgent.AgentSupervisor do
  @moduledoc stability: :stable
  @moduledoc """
  A `DynamicSupervisor` that owns `ExAgent.Server` processes.

  **Stability — Stable.**

  After an abnormal exit the supervisor restarts the Server with a new PID,
  subject to its restart limit. Calling `stop_agent/1` removes the child.
  Supply `:name` to address the replacement process. The `:agent_id` identifies
  the conversation in events and storage. With a Store, the replacement can
  restore the conversation's last confirmed snapshot.
  Omitting `:agent_id` generates one per child specification. Supply a stable
  ID to restore the conversation after a new `start_agent/1` call.

  ## Example

      {:ok, pid} = ExAgent.AgentSupervisor.start_agent(agent: my_agent, name: :dm)
      ExAgent.Server.chat(:dm, "Roll for initiative")
  """

  use DynamicSupervisor

  @doc false
  def start_link(opts \\ []) do
    DynamicSupervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    # Each agent is independent: one crashing agent must never take down the
    # others. The default `max_restarts: 3 in 5s` is far too tight for a host
    # running many agents (or a test suite crashing several at once) — a small
    # burst of unrelated crashes would terminate this supervisor, its parent
    # would restart it empty, and every other agent would vanish. A generous
    # limit still protects against a true crash storm while keeping independent
    # agent failures isolated.
    DynamicSupervisor.init(strategy: :one_for_one, max_restarts: 100, max_seconds: 5)
  end

  @doc """
  Start an `ExAgent.Server` under this supervisor. `opts` are forwarded to
  `ExAgent.Server.start_link/1`. Returns `{:ok, pid}` or `{:error, _}`.
  """
  @spec start_agent(keyword()) :: DynamicSupervisor.on_start_child()
  def start_agent(opts) when is_list(opts) do
    DynamicSupervisor.start_child(__MODULE__, {ExAgent.Server, opts})
  end

  @doc "Stop a supervised agent by pid. Returns `:ok` or `{:error, _}`."
  @spec stop_agent(pid()) :: :ok | {:error, :not_found}
  def stop_agent(pid) when is_pid(pid) do
    DynamicSupervisor.terminate_child(__MODULE__, pid)
  end
end
