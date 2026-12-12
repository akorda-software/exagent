defmodule ExAgent.Continuation.Recovery do
  @moduledoc stability: :stable
  @moduledoc """
  Supervised recovery for trusted Store namespaces.

  **Stability — Stable.**

  Add a worker to the host's supervision tree to scan one page of recovery
  candidates per interval. The Store indexes uncertain runs, claim horizons
  and timer deferrals. The worker revokes expired claims using
  `ExAgent.Continuation.recover/3`. Every mutation goes through
  the host's continuation authorizer and the journal CAS.

  Without a custom policy the worker uses
  `ExAgent.Continuation.Recovery.Policy.default/1`. For custom recovery use
  `ExAgent.Continuation.Recovery.Policy.new/2`. Its decision function receives
  `t:ExAgent.Continuation.run_details/0`
  for a recovered, uncertain run. In multi-namespace mode the details also
  contain `:namespace`. It may return one action per visit:

    * `:leave` keeps the run in the recovery inbox.
    * `:cancel` closes a run with only unconfirmed model effects.
    * `{:reconcile_model, effect_id, evidence, opts}` records confirmed
      evidence. Supply the trusted `:agent` and `:continuation` binding or
      pass `:catalog` to resolve both.
    * `{:retry_effect, effect_id, opts}` authorizes a linked attempt for a
      model or declared read. A model also requires the agent binding,
      `accept_duplicate_risk: true` and a key as documented by
      `ExAgent.Continuation.retry_effect/4`.
    * `{:reconcile_tool, effect_id, tool}` invokes the declared read-only
      lookup for an uncertain write.

  Model and tool attempts dispatch through the host's usual resume path.
  Set `:on_ready` to deliver the exact reference of a recovered ready revision
  to that path. It also delivers a committed initial Frame3 agent request
  that has yet to acquire its first claim. Give the policy a new version when
  its decisions change.
  Keep decisions, authorizers and delivery callbacks bounded.

  At a timer's `:wake_at`, Recovery authorizes `:wake_timer` and commits a
  local `:not_executed` result. The Store checks the timestamp and compares
  the revision and deferral binding. If the run's lifetime has expired,
  Recovery uses the ordinary `:expire` authorization and transition.
  """
  use GenServer

  alias ExAgent.{
    CallTimeout,
    Continuation,
    Options,
    RuntimeIdentity,
    ServerCall,
    Store,
    Telemetry,
    Tool
  }

  alias ExAgent.Continuation.{Deferral, Record, Recovery.Policy, RunHeader}
  alias ExAgent.Jobs.Durable.FollowUps
  alias ExAgent.Store.FollowUps, as: FollowUpStore
  require CallTimeout

  @label "Continuation.Recovery"
  @start_required [:store, :actor, :authorize]
  @start_options @start_required ++
                   [
                     :name,
                     :policy,
                     namespaces: nil,
                     on_ready: nil,
                     follow_ups: nil,
                     interval_ms: 5_000,
                     page_size: 50
                   ]
  @model_options [:agent, :continuation, :catalog]
  @retry_options @model_options ++ [:idempotency_key, :accept_duplicate_risk]
  @claim_statuses [:claimed, :executing]
  @ready_operations ~w(recover retry_effect reconcile reconcile_model reconcile_tool wake_timer)
  @counts %{applied: 0, replayed: 0, left: 0, rejected: 0}

  @doc validated_options: {@start_options, @start_required},
       candidate_options: [:follow_ups],
       candidate_variants: [:deliver_follow_up, :wake_timer]
  @doc """
  Start a worker. Requires `:store`, `:actor` and `:authorize`. Give it a
  scoped Store, or an unscoped Store and `:namespaces` as a list of trusted
  namespace strings or a zero-arity function returning that list. The worker
  rotates one page per namespace and refreshes the list after each rotation.

  By default the worker uses `Policy.default/0`. Supply a value from
  `Policy.default/1` as `:policy` to configure the built-in defaults.
  Supply `Policy.new/2` as `:policy` for a custom decision function.

  The optional unary `:on_ready` receives a map with `:namespace`, `:kind`,
  `:definition` and the exact `:continuation` reference. It runs after
  `:authorize` accepts `:resume` for the ready revision. Return `:ok` after
  durably scheduling that reference, `:leave` to leave it to an operator,
  or `{:error, reason}` if delivery could not be confirmed. Keep delivery
  idempotent by reference. A later pass can deliver the same ready revision
  again, including after a worker restart.

  When an elapsed timer makes a run ready, the sweep with a fresh CAS
  acknowledgement can attempt delivery. Later passes can authorize and
  deliver that same ready revision from its timer receipt.

  Optional keys are the local atom `:name`, `:interval_ms` (default 5,000)
  and `:page_size` (1–100, default 50). The first page runs after the interval.
  Supported Stores are supervised ETS and PostgreSQL. Unified migration 1
  installs the PostgreSQL recovery and timer indexes and the follow-up table.
  Backfill run headers for imported 2.x C7 journals before starting Recovery.
  A sweep can succeed while omitting imported runs that lack both projections.
  See `ExAgent.Store.Postgres.rebuild_run_headers/1`.

  Enable candidate `:follow_ups` with `[conversations: MyApp.Conversations]`
  to scan one page of due follow-ups per sweep. The authorizer receives
  `:deliver_follow_up` with a target containing `:namespace`, conversation
  `:id`, `:follow_up_id` and UTC millisecond `:retry_at`. The optional unary
  `:run_options` receives that target and supplies trusted options for the new
  turn.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    opts = options!(opts)
    GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  end

  @doc validated_options: {[timeout: CallTimeout.default()], []},
       candidate_fields: [:follow_ups]
  @doc """
  Sweep the next page immediately and return its counts. This shares the
  worker's cursor with scheduled sweeps. `:applied` counts fresh recovery
  mutations, including committed timer wakeups. With `:on_ready`, `:woken`
  counts acknowledged deliveries. A timer that commits and triggers delivery
  counts in both `:applied` and the delivery outcome (`:woken`, `:left` or
  `:rejected`). A replay counts only as `:replayed`. Invalid PostgreSQL lease
  rows count as rejected and appear under `:issues` with their physical keys
  and reasons. Other candidates in the page are still processed.
  The caller's `:timeout` defaults to 5,000 ms. A timeout after dispatch
  returns `{:error, :result_unconfirmed}`. The sweep may still finish.

  With `:follow_ups`, successful recovery scans also include the candidate field `:follow_ups`
  with the counts of `:submitted`, `:deferred` and `:rejected` deliveries,
  or the follow-up scan error. Submission can precede the durable turn start.
  """
  @spec sweep(GenServer.server(), keyword()) ::
          {:ok,
           %{
             required(:applied) => non_neg_integer(),
             required(:replayed) => non_neg_integer(),
             required(:left) => non_neg_integer(),
             required(:rejected) => non_neg_integer(),
             optional(:woken) => non_neg_integer(),
             optional(:follow_ups) =>
               %{
                 submitted: non_neg_integer(),
                 deferred: non_neg_integer(),
                 rejected: non_neg_integer()
               }
               | {:error, term()},
             optional(:issues) => [%{key: String.t(), reason: :orphan_lease | :unexpected_lease}]
           }}
          | {:error, term()}
  def sweep(worker, opts \\ []) do
    timeout = CallTimeout.from_opts!(opts, "Continuation.Recovery.sweep")
    ServerCall.call(worker, :sweep, timeout, :result_unconfirmed)
  end

  defp options!(opts) do
    opts =
      opts
      |> Options.validate!(@label, @start_options, @start_required)
      |> Keyword.put_new_lazy(:policy, &Policy.default/0)
      |> store_options!()

    Options.check!(
      is_function(opts[:authorize], 3),
      @label,
      :authorize,
      "an arity-three function"
    )

    Options.check!(
      is_nil(opts[:on_ready]) or is_function(opts[:on_ready], 1),
      @label,
      :on_ready,
      "nil or a unary function"
    )

    Options.check!(is_struct(opts[:policy], Policy), @label, :policy, "a recovery policy")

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

    Keyword.update!(opts, :follow_ups, &FollowUps.options!/1)
  end

  defp store_options!(opts) do
    case {opts[:store], opts[:namespaces]} do
      {%Store.Scope{}, nil} ->
        opts

      {store, namespaces} when is_list(namespaces) or is_function(namespaces, 0) ->
        Options.check!(
          (is_atom(store) and store not in [nil, true, false]) or
            match?({mod, _} when is_atom(mod) and mod not in [nil, true, false], store),
          @label,
          :store,
          "an unscoped Store"
        )

        Options.check!(
          is_function(namespaces, 0) or valid_namespaces?(namespaces),
          @label,
          :namespaces,
          "a list of namespace strings or a zero-arity function returning them"
        )

        Keyword.put(opts, :store, Store.normalize(store))

      _ ->
        Options.invalid!(@label, :store, "a scoped Store or an unscoped Store with :namespaces")
    end
  end

  @impl true
  def init(opts) do
    state =
      Map.merge(Map.new(opts), %{cursor: nil, remaining: [], cursors: %{}, follow_up_cursors: %{}})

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
    case Store.scope_parts(state.store) do
      {:ok, scope, _, _} -> sweep_scope(%{state | store: scope})
      :error -> sweep_namespaces(state)
    end
  end

  defp sweep_namespaces(state) do
    case rotation(state) do
      {:ok, %{remaining: []} = state} ->
        {{:ok, counts(state)}, state}

      {:ok, %{remaining: [namespace | remaining]} = state} ->
        scope = Store.scoped(state.store, namespace)
        context = %{state | store: scope, cursor: Map.get(state.cursors, namespace)}
        {reply, context} = sweep_scope(context)

        cursors =
          if context.cursor,
            do: Map.put(state.cursors, namespace, context.cursor),
            else: Map.delete(state.cursors, namespace)

        {reply,
         %{
           state
           | remaining: remaining,
             cursors: cursors,
             follow_up_cursors: context.follow_up_cursors
         }}

      {:error, _} = error ->
        event(:scan, :rejected)
        {error, state}
    end
  end

  defp rotation(%{remaining: [_ | _]} = state), do: {:ok, state}

  defp rotation(state) do
    source = state.namespaces
    namespaces = if is_function(source, 0), do: source.(), else: source

    if valid_namespaces?(namespaces) do
      namespaces = Enum.uniq(namespaces)

      {:ok,
       %{
         state
         | remaining: namespaces,
           cursors: Map.take(state.cursors, namespaces),
           follow_up_cursors: Map.take(state.follow_up_cursors, namespaces)
       }}
    else
      {:error, :invalid_namespaces}
    end
  rescue
    _ -> {:error, :invalid_namespaces}
  catch
    _, _ -> {:error, :invalid_namespaces}
  end

  defp valid_namespaces?(values) when is_list(values),
    do: Enum.all?(values, &(is_binary(&1) and RuntimeIdentity.validate(&1, "") == :ok))

  defp valid_namespaces?(_), do: false

  defp counts(%{on_ready: nil}), do: @counts
  defp counts(_), do: Map.put(@counts, :woken, 0)

  defp sweep_scope(state) do
    {reply, state} = sweep_runs(state)

    if state.follow_ups do
      namespace = Store.namespace(state.store)
      {counts, cursor} = FollowUps.sweep(state, Map.get(state.follow_up_cursors, namespace))

      cursors =
        if cursor,
          do: Map.put(state.follow_up_cursors, namespace, cursor),
          else: Map.delete(state.follow_up_cursors, namespace)

      reply = with {:ok, runs} <- reply, do: {:ok, Map.put(runs, :follow_ups, counts)}
      {reply, %{state | follow_up_cursors: cursors}}
    else
      {reply, state}
    end
  end

  defp sweep_runs(state) do
    with {:ok, %{items: headers, cursor: cursor, now: now} = page} <- recovery_page(state) do
      counts = scan_counts(state, Map.get(page, :issues, []))

      counts =
        Enum.reduce(headers, counts, fn header, counts ->
          case visit(header, now, state) do
            :skip ->
              counts

            {:rejected, _, _} ->
              Map.update!(counts, :rejected, &(&1 + 1))

            {:applied, delivery} ->
              counts |> Map.update!(:applied, &(&1 + 1)) |> Map.update!(delivery, &(&1 + 1))

            result ->
              Map.update!(counts, result, &(&1 + 1))
          end
        end)

      {{:ok, counts}, %{state | cursor: cursor}}
    else
      {:error, _} = error ->
        event(:scan, :rejected)
        {error, state}
    end
  end

  defp scan_counts(state, []), do: counts(state)

  defp scan_counts(state, issues) do
    Enum.each(issues, fn _ -> event(:scan, :rejected) end)
    Map.merge(counts(state), %{rejected: length(issues), issues: issues})
  end

  defp recovery_page(state) do
    case Store.scan_recovery(state.store, state.page_size, state.cursor, state.on_ready != nil) do
      {:error, :unsupported_store_capability} ->
        with {:ok, page} <-
               Continuation.list_runs(state.store, limit: state.page_size, after: state.cursor),
             {:ok, now} <- Store.recovery_clock(state.store) do
          {:ok, Map.put(page, :now, now)}
        end

      result ->
        result
    end
  end

  defp visit(%{id: id, status: status, revision: revision}, now, state)
       when status in @claim_statuses do
    with {:ok, %{"revision" => ^revision, "execution" => %{"lease_until" => until_ms}} = record}
         when is_integer(until_ms) and until_ms <= now <-
           Store.load_record(state.store, :agent, id),
         ^status <- RunHeader.status(record) do
      run = %{id: id, record_id: record["record_id"], revision: revision}
      opts = operation_options(state, run, :recover, nil)
      report(:recover, Continuation.recover_candidate(state.store, id, record, opts))
    else
      {:error, :not_found} -> :skip
      {:error, _} -> event(:read, :rejected)
      _ -> :skip
    end
  end

  defp visit(%{id: id, status: status, revision: revision} = header, now, state)
       when status == :uncertain or
              (status == :pending and is_map_key(header, :wake_at)) or
              (status == :ready and state.on_ready != nil) do
    case Continuation.get(state.store, id, diagnostics: true) do
      {:ok, %{revision: ^revision, status: ^status} = run} when status == :ready ->
        wake(run, state)

      {:ok, %{revision: ^revision, status: ^status} = run} ->
        advance(run, now, state)

      {:ok, _} ->
        :skip

      {:error, :not_found} ->
        :skip

      {:error, _} ->
        event(:read, :rejected)
    end
  end

  defp visit(_, _, _), do: :skip

  defp wake(%{continuation: %{} = reference} = run, state) do
    receipt =
      Enum.find(run.record["receipts"], fn {_, receipt} ->
        receipt["revision"] == run.revision and
          (receipt["operation"] in @ready_operations or
             FollowUpStore.initial_operation?(run.run_id, receipt["operation"]))
      end) || Record.initial_request_receipt(run.record)

    case receipt do
      {operation_id, _} -> deliver(run, reference, state, operation_id)
      nil -> :skip
    end
  end

  defp wake(_, _), do: :skip

  defp deliver(run, reference, state, operation_id) do
    target =
      run
      |> Map.take([:id, :record_id, :run_id, :revision, :definition, :policy, :record])
      |> Map.merge(%{namespace: state.store.namespace, operation_id: operation_id})

    with {:ok, actor_id} <- state.authorize.(state.actor, :resume, target),
         true <- Record.text?(actor_id) do
      delivery = Map.take(target, [:namespace, :definition])
      delivery = Map.merge(delivery, %{kind: run.kind, continuation: reference})

      case state.on_ready.(delivery) do
        :ok -> event(:resume, :woken)
        :leave -> event(:resume, :left)
        _ -> event(:resume, :rejected)
      end
    else
      _ -> event(:resume, :rejected)
    end
  rescue
    _ -> event(:resume, :rejected)
  catch
    _, _ -> event(:resume, :rejected)
  end

  @doc false
  def advance(%{status: :uncertain} = run, _now, state), do: resolve(run, state)

  def advance(%{status: :pending, record: %{"execution" => execution}} = run, now, state) do
    case Deferral.next_timer(execution) do
      {at, id, _} = timer when at <= now ->
        opts = operation_options(state, run, :wake_timer, id)

        case Continuation.wake_timer(state.store, run, timer, [diagnostics: true] ++ opts) do
          {:ok, %{replayed: false, continuation: %{} = reference} = result}
          when is_function(state.on_ready, 1) ->
            event(:wake_timer, :applied)
            run = %{run | revision: result.revision, record: result.record}
            {:applied, deliver(run, reference, state, opts[:operation_id])}

          {:error, :expired} ->
            opts = binding(state, run, :expire, nil)
            report(:expire, Continuation.decide(state.store, run.id, :expire, opts))

          result ->
            report(:wake_timer, result)
        end

      _ ->
        :skip
    end
  end

  def advance(%{status: status, lease_until: until_ms} = run, now, state)
      when status in @claim_statuses and is_integer(until_ms) and until_ms <= now do
    opts = binding(state, run, :recover, nil)
    report(:recover, Continuation.recover(state.store, run.id, opts))
  end

  def advance(_, _, _), do: :skip

  @doc false
  def leave, do: event(:decide, :left)

  defp resolve(run, state) do
    decision =
      Policy.decide(state.policy, run, state.store.namespace, not is_nil(state[:namespaces]))

    apply_decision(decision, run, state)
  rescue
    _ -> event(:decide, :rejected)
  catch
    _, _ -> event(:decide, :rejected)
  end

  defp apply_decision(:leave, _, _), do: leave()

  defp apply_decision(:cancel, run, state) do
    opts = binding(state, run, :cancel, nil)
    report(:cancel, Continuation.decide(state.store, run.id, :cancel, opts))
  end

  defp apply_decision({:reconcile_model, id, evidence, opts}, run, state) do
    if match?(%{kind: :model}, effect(run, id)) do
      opts = Options.validate!(opts, @label, @model_options)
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
        Policy.reference(state.policy),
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

  defp report(operation, {:error, reason}) do
    event(operation, :rejected)
    {:rejected, operation, reason}
  end

  defp event(operation, result) do
    Telemetry.execute([:continuation, :recovery], %{count: 1}, %{
      operation: operation,
      status: result
    })

    result
  end

  @impl true
  def format_status(status), do: ExAgent.Runtime.format_status(status, :redacted)
end
