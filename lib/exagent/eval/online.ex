defmodule ExAgent.Eval.Online do
  @moduledoc stability: :stable
  @moduledoc """
  Sample already confirmed terminals with an existing `ExAgent.Eval` evaluator.

  **Stability — Stable.**

  Start a supervised queue for one trusted scope and evaluator version. Obtain
  its local handle once, then use `offer/3` after the runtime acknowledgement.
  A queue admits samples without calling its owner or a Store. The evaluator
  runs in a separate task and receives a bounded view. For C7 receipts the worker
  first checks the exact final record by reading it. Evaluation never runs the
  target or dispatches its tools.

  The default is content-free. Even with `content: true` the evaluator only
  receives text explicitly authorized in an offer. Tool evidence carries the
  declared name, opaque call reference and status. Results and errors export
  without text, arguments, tool results or evaluator explanations.

  A custom evaluator receives the usual case and output fields. Its result
  view contains `:run_id` and `:status`, with scope and source in the case's
  metadata. It can receive failed or cancelled runs, including a
  `:cancelled_before_start` terminal for a queued turn with a reserved run
  ID and a confirmed `:cancelled` event for an active or paused Server turn.
  A cancellation with status `:uncertain` needs reconciliation before grading.
  Graded text is optional.
  """
  use GenServer

  alias ExAgent.{Eval, Event, Options, Result, RunError, Server, Store}
  alias ExAgent.Continuation.Record
  alias ExAgent.Eval.Online.{Durable, Export, Sample, Scoring}
  alias ExAgent.Jobs.Durable, as: DurableJobs

  @compile {:no_warn_undefined, DurableJobs}

  @idle_poll_ms 1_000
  @label "Eval.Online"
  @scoring_options [
    content: false,
    max_content_bytes: 16_384,
    timeout_ms: 5_000,
    judge_max_tokens: 512
  ]

  @enforce_keys [
    :owner,
    :table,
    :scope,
    :evaluator,
    :version,
    :threshold,
    :content,
    :max_content_bytes,
    :store_namespace
  ]
  defstruct @enforce_keys
  @opaque handle :: %__MODULE__{}

  @type outcome :: {:ok, Result.t()} | {:error, RunError.t() | term()}
  @type terminal ::
          {:run, outcome()}
          | {:server, outcome() | Event.t() | {:ok, Server.cancelled_admission_receipt()}}
          | {:session, outcome()}
          | {:session, {:ok, term(), term()}, outcome() | {:continuation, map()}}
          | {:continuation, map()}

  @typedoc """
  The bounded outcome supplied to a custom Online evaluator. Its case input,
  expected answer and output come from the content authorized in `offer/3`.
  See `ExAgent.Eval.Case.from_run/2` to project it into a regression case.
  """
  @type sample :: %{
          case: Eval.Case.t(),
          output: String.t() | nil,
          result: %{run_id: String.t(), status: atom()},
          error: atom() | nil,
          online: %{
            budget: map(),
            transcript: String.t() | nil,
            tools: [map()],
            tools_complete: boolean()
          }
        }

  @doc """
  Start a queue. Required options are `:scope` (a trusted identifier or nil)
  and `:evaluator`. The queue uses the evaluator's version by default.
  Pass `:version` to set it explicitly or to use an unversioned evaluator.
  Change the version whenever evaluator behavior changes.

  * `:sample_rate` defaults to `0.01`. Use `1.0` for every run in the scope.
  * `:capacity` defaults to 64, including the active sample.
  * `:seen_capacity` defaults to 4096 remembered keys after completion.
  * `:timeout_ms` defaults to 5000 per evaluation. The built-in judge gets
    one reviewer attempt and a `:judge_max_tokens` output limit (512 by default).
  * `:content` defaults to false. Authorized text has a combined
    `:max_content_bytes` limit (16384 by default).
  * `:store` is the authorized source Store for C7 receipts. A namespace
    supplied by the receipt must match this descriptor.
  * `:grading_backend` defaults to `:memory`. For Jobs use
    `{:durable, jobs, expires_at_ms}` with the queue's scope as the Jobs
    namespace and an absolute Unix millisecond expiry. The first admission
    fixes the deadline for this evaluation. Apply
    `ExAgent.Jobs.Durable.migration_sql/0` for durable grading.
  * `:otel` optionally receives an OTLP/HTTP JSON logs request with
    the named evaluation event. The callback runs in a background task.
    Return `:ok` after confirming dispatch and `{:error, reason}` otherwise.
    The `[:exagent, :eval, :online, :delivery]` event reports
    `:dispatched` or `:delivery_unconfirmed` using the result's ID.

  `:name` accepts the same registrations as a GenServer. Use non-secret
  identifiers for the scope, evaluator and version.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    opts =
      Options.validate!(
        opts,
        @label,
        @scoring_options ++
          [
            :scope,
            :evaluator,
            :version,
            :name,
            sample_rate: 0.01,
            capacity: 64,
            seen_capacity: 4096,
            store: nil,
            grading_backend: :memory,
            otel: nil
          ],
        [:scope, :evaluator]
      )

    opts = validate_options!(opts)
    GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  end

  @doc "Return a handle for fast local admission. Resolve it again after restarting the queue."
  @spec handle(GenServer.server()) :: handle()
  def handle(queue), do: GenServer.call(queue, :handle)

  @doc """
  Offer a confirmed result to this queue. Do this after the target returns,
  from a Server terminal event consumer, or after receiving a Session turn
  acknowledgement. Pass `{:session, reply}` with the result of
  `ExAgent.Session.chat/4`. For a turn the host commits separately, use
  `{:session, reply, outcome}` with the turn acknowledgement and run outcome
  or `{:continuation, reference}`. The worker checks exact C7 references.

  To recover a queued cancellation after a Server restart, offer
  `{:server, reply}` with the `{:ok, receipt}` from `Server.receipt/3`.
  The receipt must confirm `:cancelled_before_start` in the queue's scope.
  For an active cancellation, offer the confirmed Server event. The partial
  run reply only certifies interruption of the worker.

  Returns `{:ok, :enqueued | :not_sampled | :duplicate}` or `{:error, reason}`.
  `:full` means this sample was shed. `:unconfirmed_terminal` means the input
  was a pause, provisional failure or missing acknowledgement. A later C7
  read can discard an enqueued sample when its receipt cannot be confirmed.
  Durable grading also emits a discard if it cannot confirm an export claim.
  The queue remembers that sample in its bounded duplicate window.

  * `:content` optionally supplies a map of authorized UTF-8
    `:input`, `:output`, `:expected` and `:transcript` strings.
  * `:tools` optionally supplies `{:complete | :partial, observations}`.
    Pass each `:tool_call_finished` Event or terminal `[:exagent, :tool, :stop]`
    observation of the run once. A repeated provider ID can be a new call.
    Only the first 64 observations are retained. Use `:complete` for a
    complete capture. When omitted, C7 journal evidence is partial.
  * `:trace_context` defaults to the caller's OTel span context. Pass a context
    captured in the evaluated operation when enqueueing across a process boundary.
    `:response_id` can carry an explicitly authorized provider completion ID.

  Call from the trusted host. Server terminal Events must use the queue's
  `:scope`. A C7 receipt and any accompanying tool Events use the namespace
  of the configured source Store. Bind native results and tool-stop telemetry
  to the correct scope before offering them.
  """
  @spec offer(handle(), terminal(), keyword()) ::
          {:ok, :enqueued | :not_sampled | :duplicate} | {:error, atom()}
  def offer(%__MODULE__{} = queue, terminal, opts \\ []) do
    opts =
      Options.validate!(opts, "Eval.Online.offer", [
        :content,
        :tools,
        :trace_context,
        :response_id
      ])

    with {:ok, sample, receipt} <- Sample.terminal(terminal, queue),
         {seed, key} <- identity(queue, sample["run_id"]),
         :ok <- eligible(queue, seed, key),
         {:ok, sample} <- Sample.build(sample, receipt, opts, queue) do
      enqueue(queue, key, seed, sample, receipt)
    end
  end

  defp identity(queue, run_id) do
    seed =
      :crypto.hash(
        :sha256,
        :erlang.term_to_binary({queue.scope, run_id, queue.evaluator, queue.version})
      )

    {seed, "eval_" <> Base.url_encode64(seed, padding: false)}
  end

  defp eligible(queue, <<value::32, _::binary>>, key) do
    cond do
      value >= queue.threshold -> {:ok, :not_sampled}
      :ets.member(queue.table, {:key, key}) -> {:ok, :duplicate}
      true -> :ok
    end
  rescue
    ArgumentError -> {:error, :unavailable}
  end

  # The key, slot and work item enter the table atomically. Producers never
  # put a sample in the GenServer mailbox and cannot leak a partial reservation
  # if they die. The owner holds the slot until grading and export finish.
  defp enqueue(queue, key, seed, sample, receipt) do
    order = {:work, System.unique_integer([:positive, :monotonic])}
    reserve(queue, {:free, -1}, {order, key, seed, sample, receipt})
  rescue
    ArgumentError -> {:error, :unavailable}
  end

  defp reserve(%{table: table} = queue, previous, {order, key, seed, sample, receipt} = work) do
    case :ets.next_lookup(table, previous) do
      {index = {:free, slot}, [free]} ->
        reservation = [
          {{:slot, slot}, key},
          {{:key, key}, :pending},
          {order, {slot, key, seed, sample, receipt}}
        ]

        if :ets.insert_new(table, reservation) do
          :ets.delete_object(table, free)
          if :ets.insert_new(table, {{:wake, 0}, true}), do: send(queue.owner, :work)
          {:ok, :enqueued}
        else
          # A producer can die after reserving and before removing its hint.
          # A newer hint is published only after the old slot is deleted.
          if :ets.member(table, {:slot, slot}), do: :ets.delete_object(table, free)

          if :ets.member(table, {:key, key}),
            do: {:ok, :duplicate},
            else: reserve(queue, index, work)
        end

      _ ->
        if :ets.member(table, {:key, key}), do: {:ok, :duplicate}, else: {:error, :full}
    end
  end

  defp free_slot(table, slot), do: :ets.insert(table, {{:free, slot}, make_ref()})

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    table = :ets.new(__MODULE__, [:ordered_set, :public, write_concurrency: true])
    for slot <- 0..(opts[:capacity] - 1), do: free_slot(table, slot)

    handle = %__MODULE__{
      owner: self(),
      table: table,
      scope: detach(opts[:scope]),
      evaluator: :binary.copy(opts[:evaluator].name),
      version: :binary.copy(opts[:version]),
      threshold: trunc(opts[:sample_rate] * 4_294_967_296),
      content: opts[:content],
      max_content_bytes: opts[:max_content_bytes],
      store_namespace: detach(opts[:store] && opts[:store].namespace)
    }

    poll()
    {:ok, %{handle: handle, opts: opts, active: nil, seen: :queue.new(), seen_count: 0}}
  end

  @impl true
  def format_status(status), do: Map.put(status, :state, %{online_evaluation_queue: true})

  @impl true
  def handle_call(:handle, _from, state), do: {:reply, state.handle, state}

  @impl true
  def handle_info(:work, state) do
    :ets.delete(state.handle.table, {:wake, 0})
    {:noreply, dispatch(state)}
  end

  # Recover an insertion whose producer died before delivering the wake-up.
  def handle_info(:poll, state) do
    poll()
    {:noreply, dispatch(state)}
  end

  def handle_info({ref, disposition}, %{active: {%Task{ref: ref}, slot, key}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish(state, slot, key, disposition)}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{active: {%Task{ref: ref}, slot, key}} = state),
    do: {:noreply, finish(state, slot, key, :remember)}

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def terminate(_, %{active: {%Task{} = task, _, _}}), do: Task.shutdown(task, :brutal_kill)
  def terminate(_, _), do: :ok

  defp poll, do: Process.send_after(self(), :poll, @idle_poll_ms)

  defp dispatch(%{active: nil, handle: %{table: table}, opts: opts} = state) do
    case :ets.next(table, {:work, 0}) do
      {:work, _} = order ->
        [{^order, {slot, key, seed, sample, receipt}}] = :ets.take(table, order)
        task = Task.async(fn -> process_sample(sample, receipt, key, seed, opts) end)
        %{state | active: {task, slot, key}}

      _ ->
        state
    end
  end

  defp dispatch(state), do: state

  defp finish(state, slot, key, disposition) do
    table = state.handle.table

    state =
      if disposition == :release do
        :ets.delete(table, {:key, key})
        state
      else
        :ets.insert(table, {{:key, key}, :seen})
        remember(state, key)
      end

    :ets.delete(table, {:slot, slot})
    free_slot(table, slot)
    dispatch(%{state | active: nil})
  end

  defp remember(%{seen_count: count} = state, key) do
    seen = :queue.in(key, state.seen)

    if count == state.opts[:seen_capacity] do
      {{:value, old}, seen} = :queue.out(seen)
      :ets.delete(state.handle.table, {:key, old})
      %{state | seen: seen}
    else
      %{state | seen: seen, seen_count: count + 1}
    end
  end

  defp process_sample(sample, receipt, key, seed, opts) do
    evaluator = opts[:evaluator]
    version = opts[:version]

    case confirm(sample, receipt, opts) do
      {:ok, confirmed} ->
        start = System.monotonic_time()

        case score(confirmed, seed, evaluator, opts) do
          :export_reserved ->
            :remember

          {:discard, reason} ->
            discard(confirmed, evaluator, version, reason, opts[:timeout_ms])

          {terminal, grade, delivery} ->
            duration = System.monotonic_time() - start
            event = Export.project(terminal, evaluator, version, key, grade)
            export_result(event, duration, delivery, opts[:otel], opts[:timeout_ms])
        end

      {:error, reason} ->
        discard(sample, evaluator, version, reason, opts[:timeout_ms])
    end
  end

  defp export_result(event, duration, delivery, exporter, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout

    case claim_export(delivery, deadline) do
      {:ok, :claimed} ->
        publish_result(event, duration, delivery, exporter, deadline, timeout)
        :remember

      {:ok, :already_claimed} ->
        :remember

      _ ->
        Scoring.timed(fn -> Export.discard(event, :delivery_unconfirmed) end, timeout)
        :remember
    end
  end

  defp publish_result(event, duration, delivery, exporter, deadline, timeout) do
    acknowledging = if exporter, do: :atomics.new(1, [])

    publish = fn ->
      Export.result(event, duration)

      status =
        with :ok <- Export.dispatch(event, exporter),
             :ok <- confirm_export(delivery, deadline) do
          :dispatched
        else
          _ -> :delivery_unconfirmed
        end

      if acknowledging do
        :atomics.put(acknowledging, 1, 1)
        Export.delivery(event, status)
      end
    end

    # A stuck exporter or telemetry handler can kill the publishing task.
    # Report that uncertainty with the existing bounded fallback, once.
    case before_export_deadline(publish, deadline) do
      {:exit, _} when not is_nil(acknowledging) ->
        if :atomics.get(acknowledging, 1) == 0 do
          Scoring.timed(fn -> Export.delivery(event, :delivery_unconfirmed) end, timeout)
        end

      _ ->
        :ok
    end
  end

  defp claim_export(:memory, _deadline), do: {:ok, :claimed}

  defp claim_export({jobs, id}, deadline) do
    case before_export_deadline(fn -> DurableJobs.claim_result_export(jobs, id) end, deadline) do
      {:ok, result} -> result
      {:exit, _} -> {:error, :delivery_unconfirmed}
    end
  end

  defp confirm_export(:memory, _deadline), do: :ok

  defp confirm_export({jobs, id}, deadline) do
    if System.monotonic_time(:millisecond) < deadline,
      do: DurableJobs.confirm_result_export(jobs, id),
      else: {:error, :delivery_unconfirmed}
  end

  defp before_export_deadline(fun, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)
    if remaining > 0, do: Scoring.timed(fun, remaining), else: {:exit, :timeout}
  end

  defp discard(sample, evaluator, version, reason, timeout) do
    Scoring.timed(fn -> Export.discard(sample, evaluator, version, reason) end, timeout)
    :release
  end

  defp confirm(sample, nil, _opts), do: {:ok, sample}

  defp confirm(sample, receipt, opts) do
    case Scoring.timed(fn -> Sample.confirm(sample, receipt, opts[:store]) end, opts[:timeout_ms]) do
      {:ok, result} -> result
      {:exit, _} -> {:error, :unconfirmed_terminal}
    end
  end

  defp score(sample, seed, evaluator, opts) do
    case opts[:grading_backend] do
      :memory -> {sample, Scoring.evaluate(sample, evaluator, opts), :memory}
      {:durable, jobs, expires_at_ms} -> Durable.evaluate(jobs, expires_at_ms, seed, sample, opts)
    end
  end

  @doc false
  def scoring_options, do: @scoring_options

  @doc false
  def evaluator_reference!(evaluator, opts, label) do
    Options.check!(
      Eval.valid_evaluator?(evaluator) and Record.text?(evaluator.name),
      label,
      :evaluator,
      "an Eval evaluator with a bounded name"
    )

    version = Keyword.get(opts, :version, evaluator.version)
    Options.check!(Record.text?(version), label, :version, "a bounded identifier")
    %{"id" => evaluator.name, "version" => version}
  end

  @doc false
  def validate_scoring_options!(opts, label) do
    Options.check!(is_boolean(opts[:content]), label, :content, "a boolean")
    range!(opts, :timeout_ms, 1..30_000, label)
    range!(opts, :max_content_bytes, 1..65_536, label)
    range!(opts, :judge_max_tokens, 1..4096, label)
  end

  defp validate_options!(opts) do
    validate_scoring_options!(opts, @label)
    scope = opts[:scope]

    Options.check!(
      is_nil(scope) or Record.text?(scope),
      @label,
      :scope,
      "nil or a bounded identifier"
    )

    ref = evaluator_reference!(opts[:evaluator], opts, @label)
    opts = Keyword.put(opts, :version, ref["version"])
    range!(opts, :capacity, 1..256, @label)
    range!(opts, :seen_capacity, 1..65_536, @label)

    rate = opts[:sample_rate]

    Options.check!(
      is_number(rate) and rate >= 0 and rate <= 1,
      @label,
      :sample_rate,
      "a number from 0 to 1"
    )

    Options.check!(
      is_nil(opts[:otel]) or is_function(opts[:otel], 1),
      @label,
      :otel,
      "nil or a one-argument exporter"
    )

    Options.check!(
      is_nil(opts[:store]) or
        (match?(%Store.Scope{}, opts[:store]) and Record.text?(opts[:store].namespace)),
      @label,
      :store,
      "an authorized scoped Store for C7 receipts"
    )

    Durable.validate_grading_backend!(opts[:grading_backend], scope)
    opts
  end

  defp range!(opts, key, range, label),
    do:
      Options.check!(
        opts[key] in range,
        label,
        key,
        "an integer from #{range.first} to #{range.last}"
      )

  defp detach(nil), do: nil
  defp detach(id), do: :binary.copy(id)
end
