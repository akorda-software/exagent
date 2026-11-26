defmodule ExAgent.Continuation.Recovery do
  @moduledoc stability: :candidate
  @moduledoc """
  Supervised recovery for one trusted Store namespace.

  **Stability — Candidate.**

  Add a worker to the host's supervision tree to scan one page per interval.
  The worker reads claim horizons against the Store clock. It revokes expired
  claims using `ExAgent.Continuation.recover/3`. Every mutation goes through
  the host's continuation authorizer and the journal CAS.

  The host's `:decide` callback receives `t:ExAgent.Continuation.run_details/0`
  for a recovered, uncertain run. It may return one action per visit:

    * `:leave` keeps the run in the recovery inbox.
    * `:cancel` closes a run with only unconfirmed model effects.
    * `{:reconcile_model, effect_id, evidence, opts}` records confirmed
      evidence. Supply the trusted `:agent` and `:continuation` binding.
    * `{:retry_effect, effect_id, opts}` authorizes a linked attempt for a
      model or declared read. A model also requires the agent binding,
      `accept_duplicate_risk: true` and a key as documented by
      `ExAgent.Continuation.retry_effect/4`.
    * `{:reconcile_tool, effect_id, tool}` invokes the declared read-only
      lookup for an uncertain write.

  Model and tool attempts dispatch through the host's usual resume path.
  Give the policy a new version when its decisions change. Keep decisions
  and authorizers bounded.
  """
  use GenServer

  alias ExAgent.{CallTimeout, Continuation, Options, ServerCall, Store, Telemetry, Tool}
  alias ExAgent.Continuation.Record
  require CallTimeout

  @label "Continuation.Recovery"
  @model_options [:agent, :continuation]
  @retry_options @model_options ++ [:idempotency_key, :accept_duplicate_risk]
  @claim_statuses [:claimed, :executing]

  @doc """
  Start a worker. Requires a scoped `:store`, `:actor`, `:authorize`,
  a versioned `:policy` reference with string keys and a unary `:decide`.
  Optional keys are the local atom `:name`, `:interval_ms` (default 5,000)
  and `:page_size` (1–100, default 50). The first page runs after the interval.
  Supported Stores are supervised ETS and PostgreSQL.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    opts = options!(opts)
    GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  end

  @doc """
  Sweep the next page immediately and return its counts. This shares the
  worker's cursor with scheduled sweeps. A timeout after dispatch returns
  `{:error, :result_unconfirmed}`. The sweep may still finish.
  """
  @spec sweep(GenServer.server(), keyword()) ::
          {:ok,
           %{
             applied: non_neg_integer(),
             replayed: non_neg_integer(),
             left: non_neg_integer(),
             rejected: non_neg_integer()
           }}
          | {:error, term()}
  def sweep(worker, opts \\ []) do
    timeout = CallTimeout.from_opts!(opts, "Continuation.Recovery.sweep")
    ServerCall.call(worker, :sweep, timeout, :result_unconfirmed)
  end

  defp options!(opts) do
    opts =
      Options.validate!(
        opts,
        @label,
        [:name, :store, :actor, :authorize, :policy, :decide, interval_ms: 5_000, page_size: 50],
        [:store, :actor, :authorize, :policy, :decide]
      )

    Options.check!(is_struct(opts[:store], Store.Scope), @label, :store, "a scoped Store")

    Options.check!(
      is_function(opts[:authorize], 3),
      @label,
      :authorize,
      "an arity-three function"
    )

    Options.check!(Record.reference?(opts[:policy]), @label, :policy, "a versioned reference")
    Options.check!(is_function(opts[:decide], 1), @label, :decide, "a unary function")
    Options.check!(opts[:page_size] in 1..100, @label, :page_size, "an integer in 1..100")

    interval = opts[:interval_ms]

    Options.check!(
      CallTimeout.is_finite_timeout(interval) and interval > 0,
      @label,
      :interval_ms,
      "a positive finite timeout"
    )

    if Keyword.has_key?(opts, :name) do
      name = opts[:name]

      Options.check!(
        is_atom(name) and name not in [nil, false, true, :undefined],
        @label,
        :name,
        "a local registered atom"
      )
    end

    opts
  end

  @impl true
  def init(opts) do
    state = Map.put(Map.new(opts), :cursor, nil)
    schedule(state)
    {:ok, state}
  end

  @impl true
  def handle_call(:sweep, _from, state) do
    {reply, state} = sweep_page(state)
    {:reply, reply, state}
  end

  def handle_call(_, _, state), do: {:reply, {:error, :unsupported_request}, state}

  @impl true
  def handle_info(:sweep, state) do
    {_reply, state} = sweep_page(state)
    schedule(state)
    {:noreply, state}
  end

  def handle_info(_, state), do: {:noreply, state}

  defp schedule(state), do: Process.send_after(self(), :sweep, state.interval_ms)

  defp sweep_page(state) do
    with {:ok, %{items: headers, cursor: cursor}} <-
           Continuation.list_runs(state.store, limit: state.page_size, after: state.cursor),
         {:ok, now} <- Store.recovery_clock(state.store) do
      counts =
        Enum.reduce(headers, %{applied: 0, replayed: 0, left: 0, rejected: 0}, fn header,
                                                                                  counts ->
          case visit(header, now, state) do
            :skip -> counts
            result -> Map.update!(counts, result, &(&1 + 1))
          end
        end)

      {{:ok, counts}, %{state | cursor: cursor}}
    else
      {:error, _} = error ->
        event(:scan, :rejected)
        {error, state}
    end
  end

  defp visit(%{id: id, status: status, revision: revision}, now, state)
       when status in [:uncertain | @claim_statuses] do
    case Continuation.get(state.store, id) do
      {:ok, %{revision: ^revision, status: ^status} = run} ->
        if status == :uncertain, do: resolve(run, state), else: revoke(run, now, state)

      {:ok, _} ->
        :skip

      {:error, :not_found} ->
        :skip

      {:error, _} ->
        event(:read, :rejected)
    end
  end

  defp visit(_, _, _), do: :skip

  defp revoke(%{lease_until: until_ms} = run, now, state)
       when is_integer(until_ms) and until_ms <= now do
    opts = binding(state, run, :recover, nil)
    report(:recover, Continuation.recover(state.store, run.id, opts))
  end

  defp revoke(_, _, _), do: :skip

  defp resolve(run, state) do
    apply_decision(state.decide.(run), run, state)
  rescue
    _ -> event(:decide, :rejected)
  catch
    _, _ -> event(:decide, :rejected)
  end

  defp apply_decision(:leave, _, _), do: event(:decide, :left)

  defp apply_decision(:cancel, run, state) do
    opts = binding(state, run, :cancel, nil)
    report(:cancel, Continuation.decide(state.store, run.id, :cancel, opts))
  end

  defp apply_decision({:reconcile_model, id, evidence, opts}, run, state) do
    if match?(%{kind: :model}, effect(run, id)) do
      opts = Options.validate!(opts, @label, @model_options, @model_options)
      opts = opts ++ binding(state, run, :reconcile_model, id)

      report(
        :reconcile_model,
        Continuation.reconcile_model(state.store, run.id, id, evidence, opts)
      )
    else
      event(:reconcile_model, :rejected)
    end
  end

  defp apply_decision({:retry_effect, id, opts}, run, state) do
    opts = Options.validate!(opts, @label, @retry_options)

    with true <- retry_allowed?(effect(run, id), opts),
         %{} = saved <- Enum.find(run.retryable_effects, &(&1.effect_id == id)) do
      opts = opts ++ operation_options(state, run, :retry_effect, id)
      report(:retry_effect, Continuation.retry_effect(state.store, run.id, saved, opts))
    else
      _ -> event(:retry_effect, :rejected)
    end
  end

  defp apply_decision({:reconcile_tool, id, %Tool{} = tool}, run, state) do
    if match?(%{kind: :tool, effect: :write}, effect(run, id)) do
      opts = [tool: tool] ++ binding(state, run, :reconcile_tool, id)
      report(:reconcile_tool, Continuation.reconcile_tool(state.store, run.id, id, opts))
    else
      event(:reconcile_tool, :rejected)
    end
  end

  defp apply_decision(_, _, _), do: event(:decide, :rejected)

  defp effect(run, id),
    do: Enum.find(run.effects, &(&1.effect_id == id and &1.state == :uncertain))

  defp retry_allowed?(%{kind: :model}, opts),
    do: opts[:accept_duplicate_risk] === true

  defp retry_allowed?(%{kind: :tool, effect: :read}, opts),
    do: opts[:accept_duplicate_risk] in [nil, false]

  defp retry_allowed?(_, _), do: false

  defp binding(state, run, action, effect_id),
    do:
      [record_id: run.record_id, revision: run.revision] ++
        operation_options(state, run, action, effect_id)

  defp operation_options(state, run, action, effect_id) do
    {:ok, digest} =
      Record.digest([
        state.policy,
        state.store.namespace,
        run.id,
        run.record_id,
        run.revision,
        Atom.to_string(action),
        effect_id
      ])

    [operation_id: "recovery-" <> digest, actor: state.actor, authorize: state.authorize]
  end

  defp report(operation, {:ok, %{replayed: true}}), do: event(operation, :replayed)
  defp report(operation, {:ok, _}), do: event(operation, :applied)
  defp report(operation, {:error, _}), do: event(operation, :rejected)

  defp event(operation, result) do
    Telemetry.execute([:continuation, :recovery], %{count: 1}, %{
      operation: operation,
      status: result
    })

    result
  end

  @impl true
  def format_status(status), do: %{status | state: :redacted}
end
