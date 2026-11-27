defmodule ExAgent.Observability.ReqLLM.Maintenance do
  @moduledoc stability: :candidate
  @moduledoc """
  Optional application-supervised cleanup of the integrated ReqLLM bridge.

  **Stability — Candidate.**

  Attach `ExAgent.Observability.ReqLLM` once after the host SDK is configured,
  then include this child in the application's supervision tree:

      {ExAgent.Observability.ReqLLM.Maintenance,
       ttl_ms: 120_000, interval_ms: 30_000}

  Both options are required positive integers in milliseconds. **Choose a TTL
  longer than every allowed live ReqLLM request**, including standalone calls,
  streaming and retries. Pruning is based on age, not process liveness. A shorter
  TTL can remove a live request's tracking and lose its terminal diagnostics.
  This child does not configure or enforce the application's request deadlines.

  Each node-local worker periodically calls ReqLLM's public pruning API for the
  integrated handler only. It stays dormant when that handler is absent. It
  never attaches/detaches a bridge, starts an SDK, finishes a span or prunes
  another handler. Stopping the child leaves the host's tracing configuration
  intact. Each worker schedules its next timer after the current pass.

  `stats/0` exposes the default worker's numeric cleanup counters and status,
  without request IDs, content or span data. Counters reset on restart.
  ReqLLM scans its matching entries; its transient allocation and the overall
  table size are not a hard memory bound. Request admission remains host-owned.
  No child is installed automatically by ExAgent or
  `ExAgent.Observability.ReqLLM.attach/1`.
  """

  use GenServer
  alias ExAgent.Options
  alias ExAgent.Observability.ReqLLM, as: Integration

  @label "ReqLLM.Maintenance"

  @type stats :: %{
          ticks: non_neg_integer(),
          passes: non_neg_integer(),
          pruned_entries: non_neg_integer(),
          last_pruned_entries: non_neg_integer(),
          status: :waiting | :active | :detached
        }

  @doc """
  Start the worker through the application's supervision tree.

  Requires a positive integer `:ttl_ms` and an `:interval_ms` in `1..4_294_967_295`.
  The optional `:name` is a local registered atom and defaults to this module.
  Invalid configuration raises `ArgumentError` before starting the worker.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(options) do
    opts =
      Options.validate!(options, @label, [:ttl_ms, :interval_ms, name: __MODULE__], [
        :ttl_ms,
        :interval_ms
      ])

    Options.check!(
      is_integer(opts[:ttl_ms]) and opts[:ttl_ms] > 0,
      @label,
      :ttl_ms,
      "a positive integer"
    )

    Options.check!(
      opts[:interval_ms] in 1..4_294_967_295,
      @label,
      :interval_ms,
      "an integer in 1..4_294_967_295"
    )

    name = opts[:name]

    Options.check!(
      is_atom(name) and name not in [nil, false, true, :undefined],
      @label,
      :name,
      "a local registered atom"
    )

    GenServer.start_link(__MODULE__, Map.new(opts), name: name)
  end

  @doc """
  Read the default worker's counters. Returns `{:error, :unavailable}` when it is not
  running or does not reply within five seconds.
  """
  @spec stats() :: stats() | {:error, :unavailable}
  def stats, do: ExAgent.ServerCall.call(__MODULE__, :stats, 5_000, :unavailable)

  @impl true
  def init(config) do
    state = %{
      ttl_ms: config.ttl_ms,
      interval_ms: config.interval_ms,
      ticks: 0,
      passes: 0,
      pruned_entries: 0,
      last_pruned_entries: 0,
      status: :waiting,
      timer: nil
    }

    {:ok, schedule(state)}
  end

  @impl true
  def handle_call(:stats, _from, state) do
    {:reply, Map.drop(state, [:ttl_ms, :interval_ms, :timer]), state}
  end

  @impl true
  def handle_info({:timeout, ref, :prune}, %{timer: ref} = state) do
    state = %{state | ticks: state.ticks + 1}

    state =
      if attached?() do
        count = Integration.prune_stale_spans(state.ttl_ms)

        %{
          state
          | passes: state.passes + 1,
            pruned_entries: state.pruned_entries + count,
            last_pruned_entries: count,
            status: :active
        }
      else
        %{state | last_pruned_entries: 0, status: :detached}
      end

    {:noreply, schedule(state)}
  end

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def terminate(_, state) do
    Process.cancel_timer(state.timer)
    :ok
  end

  defp schedule(state) do
    %{state | timer: :erlang.start_timer(state.interval_ms, self(), :prune)}
  end

  defp attached? do
    Enum.any?(:telemetry.list_handlers([:req_llm, :request, :start]), fn handler ->
      handler.id == Integration and
        handler.function == (&ReqLLM.OpenTelemetry.handle_event/4) and
        Keyword.keyword?(handler.config) and
        Keyword.get(handler.config, :adapter) == Integration
    end)
  end
end
