defmodule ExAgent.Jobs do
  @moduledoc stability: :stable
  @moduledoc """
  Background jobs: tools and sub-agents that keep working while the agent goes on.

  **Stability — Stable.**

  A long tool call normally blocks the run until it returns, and is killed by the
  tool timeout. With `ExAgent.Jobs`, the tool returns a job ID as soon as the
  store acknowledges the start. The model can keep working, or talking to the user, and
  later read the result with `job_status` or `wait_job`. A finished job can
  submit a host `ExAgent.Message.Part.JobNotice` to start a new Server turn.

  Supervise a distinct Jobs process for each application scope:

      children = [{ExAgent.Jobs, name: MyApp.Jobs}]

  Make any tool, or a whole agent, run in the background:

      research = ExAgent.Jobs.agent_tool(
        jobs: MyApp.Jobs,
        name: "research",
        description: "Research a topic in depth. Takes minutes.",
        agent: research_agent,
        notify: fn job, ctx -> ExAgent.Jobs.notify_server(ctx.deps.server, job) end
      )

      crawl = ExAgent.Jobs.background(crawl_tool, jobs: MyApp.Jobs)

      ExAgent.new(model: model, tools: [research, crawl | ExAgent.Jobs.tools(MyApp.Jobs)])

  `tools/2` binds `job_status`, `wait_job` and `cancel_job` to the supplied
  Jobs process. Use the notice's job ID to read the result or failure details
  from that process. Waiting reads the job without changing its configured
  delivery. Omit `:notify` or set it to `nil` for query-only delivery.
  Unexpected interruptions report the category and ask the reader to check
  for effects before repeating the work. A background agent's run failure
  contributes a diagnostic category and, for provider errors, its provider
  and HTTP status when available. Return `{:tool_error, "message for the reader"}`
  or `{:error, "message for the reader"}` to provide deliberate failure text.
  Other failure reasons are summarized: atoms, numbers and tuples of them are
  shown, while maps and lists inside a reason appear as `:details_withheld`.
  A job's function follows the tool result contract (`t:ExAgent.Tool.result/0`):
  any other shape, such as a returned `%ExAgent.ModelRetry{}`, fails the job
  as an unsupported result.

  ## Boundaries

  Jobs are volatile, like the Server's queue: they live in this process tree and
  are lost on restart; a lost job is reported as unknown, and the job tools
  report an unreachable store to the model instead of failing the run. Starting a job is the
  tool call's outcome, so permissions, approvals and persisted continuations see
  the start, not the job's later effects. A job runs outside the run that started
  it: run deadlines, usage limits and cancellation do not apply to it, and its
  token usage is not added to that run. The tool receives a copy of the run
  context; run-scoped handles in it (such as `execution_scope` for
  `ExAgent.run_child/4`) are closed once the starting run ends, so background
  tools must not depend on them.

  Background submission tools return `"running"` on immediate dispatch,
  `"queued"` on admission to the optional FIFO, and
  `"not_started"` on a confirmed refusal or observed absence before sending.
  If the tool is still running when the store call times out (normally after
  five seconds) or exits after submission, it returns `"unknown"` with the job
  ID for use with `job_status`. A shorter agent `:tool_timeout` can end the tool
  before it returns the ID, even though the queued job may still start.
  Check the completion notification or the host's record for the business
  operation before resubmitting. A missing volatile record cannot establish whether work ran.
  Cross-node delivery and subsequent lookups can race. A store answers a request
  it does not know, such as one from another release, with
  `{:error, :unsupported_request}` instead of stopping its jobs; run the same
  release on a remote store and its clients.

  Options for `start_link/1`:

    * `:max_running` — concurrent jobs (default `8`). The same number limits
      notification slots separately. A job with `:notify` occupies a notification
      slot until its callback exits or Jobs finishes the job without invoking it.
    * `:max_queued` — additional jobs allowed to wait for an execution slot
      (default `0`). Dispatch follows admission order. At capacity, submission
      returns `{:error, :busy}`. Each waiting job retains its function and
      captures, and reserves its notification slot at admission if requested.
      An unavailable notification slot also causes an immediate `:busy`.
      The queue belongs to this store on this node. Use `ExAgent.Jobs.Durable`
      with Oban for persisted work processed across replicas.
    * `:store_label` — optional nonempty UTF-8 label for the queue-depth gauge.
      It defaults to the registered name or, for an anonymous store, its PID as
      text. Give an anonymous store a fixed label to keep its series across restarts.
    * `:max_finished` — finished jobs kept for status queries (default `256`,
      oldest dropped first).
    * `:max_result_bytes` — result text kept per job (default `65_536`, minimum
      `256`); longer results keep their beginning and end, as
      `ExAgent.Tool.OutputLimit` does. Results are converted to text inside the
      job process. For structured results, Jobs checks the encoded JSON before
      shortening it. If the encoder raises, throws or exits, or the JSON is
      invalid or contains duplicate keys, Jobs keeps bounded Elixir inspect text.
      When the text is a slice of a larger binary, finished jobs retain only
      the slice. Failure messages, including tool retry messages, keep at most
      2,048 bytes of UTF-8 text. Invalid byte sequences become `?`.
    * `:timeout` — default job timeout in milliseconds (default `900_000`).
      Store and per-job timeouts accept `1..4_294_967_295` milliseconds.
      A single deadline covers queueing, execution and result encoding.

  Telemetry: `[:exagent, :job, :start]` (`%{system_time}`) and
  `[:exagent, :job, :stop]` (`%{duration}`), with metadata `%{job_id, name}` and,
  on stop, `status` and qualified usage and cost metadata. The start timestamp
  is the VM's system time at admission.
  Duration is monotonic elapsed time in native units until the store processes
  completion, including task startup and synchronous start handlers.
  For queued jobs the duration includes the queue wait. The optional
  `:enqueue`, `:dequeue` and `:queue_depth` events under `[:exagent, :job]`
  measure queue wait and depth. See `ExAgent.Telemetry.metrics/0`.
  """

  use GenServer

  alias ExAgent.{CallTimeout, ErrorProjection, Run, RunContext, RunEvent, ServerCall, Tool}
  alias ExAgent.Message.Part.JobNotice
  alias ExAgent.Message.Usage

  defmodule Job do
    @moduledoc stability: :stable
    @moduledoc candidate_variants: [
                 :catalog_diagnostics,
                 :shared_spend_budget_diagnostics,
                 :timer_retry_at
               ]
    @moduledoc """
    A job snapshot returned by either Jobs backend. Both report `id`, `name`,
    `status`, bounded `result` text and an optional `error` diagnostic.
    `:backend` identifies where the snapshot came from.

    **Stability — Stable.**

    Volatile Jobs include `started_at` (admission time, including for
    `:queued` jobs) and, on completion, `finished_at`.
    Durable Jobs include the persisted `notification` state (`"pending"`,
    `"sending"`, `"admitted"`, `"unconfirmed"`, `"disabled"` or `"abandoned"`).
    A durable job can expose a typed quota refusal or deadline in
    `:diagnostic` and bounded text for display in `:error`. A ready job with
    a certified quota wait has a UTC `:retry_at` timestamp. A pending job
    with an open timer reports its next wake or its earlier expiry in `:retry_at`.
    A volatile job interrupted by its actor's orderly stop has status
    `:cancelled` and diagnostic `%{type: "actor_stopped", effect: :unknown}`.
    An actor job retired while still in the FIFO reports `effect: :not_started`.
    Terminal reports include qualified `:usage` when available.
    `:usage_status` is `:unknown` with no measured counts, `:partial` with
    known subtotals or `:complete` with full input and output coverage. A numeric
    `:cost_cents` is an estimate with `:cost_status` of `:known`. A partial
    subtotal, when available, stays under `usage.accounting["cost"]`.
    The other backend's fields are `nil`.
    """
    defstruct [
      :id,
      :name,
      :status,
      :result,
      :error,
      :diagnostic,
      :retry_at,
      :started_at,
      :finished_at,
      :notification,
      :usage,
      :cost_cents,
      usage_status: :unknown,
      cost_status: :unknown,
      backend: :volatile
    ]

    @type volatile_status :: :queued | :running | :succeeded | :failed | :timeout | :cancelled
    @type durable_status ::
            :queued
            | :starting
            | :running
            | :pending
            | :approved
            | :ready
            | :blocked
            | :recovery_required
            | :expiry_due
            | :succeeded
            | :failed
            | :denied
            | :expired
            | :cancelled
    @type status :: volatile_status() | durable_status()
    @typedoc """
    A committed refusal has a `:type` of `"rate_limited"`,
    `"rate_limiter_migration_required"`, `"usage_limit_exceeded"`,
    `"accounting_unavailable"` or `"deadline_exceeded"`. A rate or spend
    includes the requested wait in milliseconds or a wait category.
    A certified initial spend refusal with an unknown wait is ready to
    recheck at `:retry_at`. An unknown provider-quota wait retains the
    claim for recovery. A job that lost its execution lease reports
    `"continuation_lease_expired"` when its claim becomes recoverable.
    """
    @type diagnostic ::
            %{type: String.t(), wait_ms: non_neg_integer() | :infinity | :queue_full | :unknown}
            | %{
                type: String.t(),
                limit: String.t(),
                wait_ms: pos_integer() | :infinity | :unknown
              }
            | %{type: String.t(), dimension: String.t(), cause: String.t()}
            | %{type: String.t(), version: 1}
            | %{type: String.t()}
            | %{type: String.t()}

    @type t :: %__MODULE__{
            id: String.t(),
            name: String.t(),
            backend: :volatile | :durable,
            status: status(),
            result: String.t() | nil,
            error: String.t() | nil,
            diagnostic: diagnostic() | nil,
            retry_at: DateTime.t() | nil,
            started_at: DateTime.t() | nil,
            finished_at: DateTime.t() | nil,
            notification: String.t() | nil,
            usage: Usage.t() | nil,
            usage_status: :complete | :partial | :unknown,
            cost_cents: number() | nil,
            cost_status: :known | :unknown
          }

    @doc false
    def with_accounting(job, usage), do: struct!(job, ExAgent.UsageCoverage.project(usage))
  end

  defmodule State do
    @moduledoc false
    # Crash reports print callback arguments, including this state, in the stacktrace.
    @derive {Inspect, only: []}
    defstruct [
      :sup,
      :opts,
      jobs: %{},
      running: %{},
      queue: :queue.new(),
      queued: %{},
      reserved_notices: 0,
      notices: %{},
      exec_watchers: %{},
      finished: nil,
      waiters: %{}
    ]
  end

  @type server :: GenServer.server()
  @type notify :: (Job.t() -> term()) | nil

  @defaults [
    max_running: 8,
    max_queued: 0,
    max_finished: 256,
    max_result_bytes: 65_536,
    timeout: 900_000
  ]
  @start_options [:name, :namespace, :store_label | @defaults]
  @max_timeout_ms 4_294_967_295
  @wait_call_slack 5_000
  @max_wait_ms @max_timeout_ms - @wait_call_slack
  @query_messages %{
    not_found:
      "No retained record for this job. It may never have started, expired from history, or been lost on restart.",
    unavailable: "The job store is unavailable right now. Try again later.",
    timeout: "The wait expired before the job store returned a state. Check job_status.",
    invalid_record_key: "Use the job ID returned by the submission tool.",
    missing_exagent_jobs_table: "Ask the host to install the durable Jobs migration.",
    jobs_migration_required: "Ask the host to update the durable Jobs admission schema.",
    missing_exagent_snapshots_table: "Ask the host to install the continuation Store migrations.",
    record_mismatch: "Ask the host to check the continuation bound to this job.",
    store_option_required: "Ask the host to enable segments on the job worker.",
    unsupported_store_format:
      "Ask the host to deploy a reader that supports the job's Store format."
  }

  # ---------------------------------------------------------------------------
  # Process API
  # ---------------------------------------------------------------------------

  @doc validated_options: {@start_options, []}
  @doc """
  Start a job store with the options listed in the module documentation.
  The optional `:name` registers the store. Unknown or duplicate keys raise
  `ArgumentError` before the store starts.
  """
  def start_link(opts \\ []) do
    unless Keyword.keyword?(opts), do: raise(ArgumentError, "Jobs options must be a keyword list")

    {name, opts} =
      case Keyword.validate(opts, @start_options) do
        {:ok, validated} ->
          Keyword.pop(validated, :name)

        {:error, keys} ->
          raise ArgumentError, "unknown or duplicate Jobs options: #{inspect(keys)}"
      end

    unless is_integer(opts[:max_queued]) and opts[:max_queued] >= 0,
      do: raise(ArgumentError, "max_queued must be a non-negative integer")

    for key <- Keyword.keys(@defaults) -- [:max_queued] do
      value = Keyword.fetch!(opts, key)

      unless is_integer(value) and value > 0,
        do: raise(ArgumentError, "#{key} must be a positive integer, got: #{inspect(value)}")
    end

    checked_timeout!(opts[:timeout])

    if Keyword.has_key?(opts, :store_label) and
         not (is_binary(opts[:store_label]) and opts[:store_label] != "" and
                String.valid?(opts[:store_label])),
       do: raise(ArgumentError, "invalid Jobs option :store_label")

    unless is_nil(opts[:namespace]) or
             (is_binary(opts[:namespace]) and opts[:namespace] != "" and
                String.valid?(opts[:namespace])),
           do: raise(ArgumentError, "invalid Jobs option :namespace")

    unless opts[:max_result_bytes] >= 256,
      do: raise(ArgumentError, "max_result_bytes must be at least 256")

    GenServer.start_link(__MODULE__, {name, opts}, if(name, do: [name: name], else: []))
  end

  @doc """
  Run `fun` as a background job named `name`. Options: `:timeout` (ms) and
  `:notify`, a one-argument function called with the finished `Job`. Use
  `notify: nil` (the default) for query-only delivery. The store ignores the
  callback's return value and skips it after a successful cancellation. Returns
  `{:ok, job}` with status `:queued` when a wait slot is used. Returns
  `{:error, :busy}` when all execution and wait slots are occupied or this job needs a notification
  slot and all of those slots are occupied.

  A caller may supply an opaque `:id` of 1 to 128 visible ASCII bytes to
  correlate submission and execution. A retained ID returns
  `{:error, :job_id_in_use}` without starting work. An absent ID after eviction
  or restart is not evidence for resubmission.

  The name must be valid UTF-8. An invalid byte sequence raises `ArgumentError`
  before submission. When the name is a slice of a larger binary, the admitted
  job retains only the bytes of its name. The job function can retain anything
  it captures.

  Returns `{:error, :unavailable}` if the store is observed absent before
  sending, or `{:error, {:delivery_unconfirmed, job_id}}` if the submission
  exits without a reply. The job may still run. Use that ID with `status/2`
  or `wait/3` when the store is reachable before submitting the work again.

  The timeout starts at admission. A job expiring in the queue finishes
  with status `:timeout` and error `"Timed out before execution."`.
  The timeout includes result
  encoding. The worker checks the deadline again after preparing its result
  and reports `:timeout` if the deadline has passed or been reached. A
  separate process can also stop the worker before it sends its result.
  A result sent on time is preserved even if the store is busy. The store publishes
  the terminal state and notification when it processes the result or exit.
  Effects already performed remain, and uninterruptible native code can
  delay task exit.
  """
  @spec start(server(), String.t(), (-> term()), keyword()) ::
          {:ok, Job.t()}
          | {:error, :busy | :unavailable | :job_id_in_use | {:delivery_unconfirmed, String.t()}}
  def start(jobs, name, fun, opts \\ []) when is_binary(name) and is_function(fun, 0) do
    validate_opts!(opts, "Jobs.start", [:id, :notify, :timeout])
    notify = Keyword.get(opts, :notify)
    timeout = checked_timeout!(Keyword.get(opts, :timeout))

    {command, id} =
      case Keyword.fetch(opts, :id) do
        {:ok, id} -> {:start_with_id, id}
        :error -> {:start, new_id()}
      end

    ExAgent.Options.check!(
      is_binary(id) and byte_size(id) in 1..128 and Regex.match?(~r/\A[\x21-\x7e]+\z/, id),
      "Jobs.start",
      :id,
      "1..128 visible ASCII bytes"
    )

    unless is_nil(notify) or is_function(notify, 1),
      do: raise(ArgumentError, "notify must be a one-argument function")

    validate_name!(name)
    submit(jobs, {command, detach(id), name, fun, notify, timeout})
  end

  @doc false
  def validate_watched!(name, fun, opts \\ []) when is_binary(name) and is_function(fun, 0) do
    validate_opts!(opts, "Jobs.start", [:id, :timeout])
    timeout = checked_timeout!(Keyword.get(opts, :timeout))

    {command, id} =
      case Keyword.fetch(opts, :id) do
        {:ok, id} -> {:start_with_id, id}
        :error -> {:start, new_id()}
      end

    ExAgent.Options.check!(
      is_binary(id) and byte_size(id) in 1..128 and Regex.match?(~r/\A[\x21-\x7e]+\z/, id),
      "Jobs.start",
      :id,
      "1..128 visible ASCII bytes"
    )

    validate_name!(name)
    {command, detach(id), timeout}
  end

  @doc false
  def start_watched(jobs, name, fun, watcher, token, opts, call_timeout, bind)
      when is_binary(name) and is_function(fun, 0) and is_pid(watcher) and is_reference(token) do
    {command, id, timeout} = validate_watched!(name, fun, opts)
    call_timeout = CallTimeout.validate!(call_timeout)

    ServerCall.call(
      jobs,
      {:start_watched, command, id, name, fun, timeout, watcher, token, bind},
      call_timeout,
      {:delivery_unconfirmed, id}
    )
  end

  @doc false
  def retire_execution({pid, marker}) do
    :atomics.compare_exchange(marker, 1, 0, 2)
    Process.exit(pid, :kill)
  end

  @doc """
  Current state of a job. Returns `{:error, :unavailable}` if the store does
  not reply within five seconds: a read has no effect to confirm.
  """
  @spec status(server(), String.t()) :: {:ok, Job.t()} | {:error, :not_found | :unavailable}
  def status(jobs, id), do: ServerCall.call(jobs, {:status, id}, 5_000, :unavailable)

  @doc false
  def erase_job(jobs, id), do: ServerCall.call(jobs, {:erase_job, id}, 5_000, :result_unconfirmed)

  @doc """
  Wait through queueing and execution for a job to finish. If the wait
  expires first, return the current snapshot. Supply a positive
  `timeout` in milliseconds. Use `status/2` for a single read.
  For a local store, time spent waiting in its mailbox counts toward that timeout.
  The maximum is `4_294_962_295` ms, leaving five seconds for call overhead.
  Waiting on a finished job reads its retained result even if its notification
  has already been sent. Waiting never affects completion delivery.
  If the caller exits or its node disconnects, the store removes that wait
  when it observes the loss. The job continues running.
  Returns `{:error, :unavailable}` if the store does not reply within the wait
  and its call overhead.
  """
  @spec wait(server(), String.t(), pos_integer()) ::
          {:ok, Job.t()} | {:error, :not_found | :unavailable}
  def wait(jobs, id, timeout) do
    validate_wait!(timeout)

    call_timeout = timeout + @wait_call_slack

    case GenServer.whereis(jobs) do
      pid when is_pid(pid) and node(pid) == node() ->
        deadline = System.monotonic_time(:millisecond) + call_timeout
        ServerCall.call(pid, {:wait, id, timeout, deadline}, call_timeout, :unavailable)

      server ->
        # Another VM has its own monotonic clock, so a remote wait has no deadline.
        ServerCall.call(server || jobs, {:wait, id, timeout, nil}, call_timeout, :unavailable)
    end
  end

  @doc false
  def validate_wait!(timeout) do
    ExAgent.Options.check!(
      is_integer(timeout) and timeout in 1..@max_wait_ms,
      "Jobs.wait",
      :timeout,
      "an integer in 1..#{@max_wait_ms} milliseconds"
    )
  end

  @doc """
  Stop a running job or remove a queued job before its function is called.
  Both return a `:cancelled` snapshot on successful cancellation. A finished
  job is returned unchanged.

  The relative `:timeout` (5,000 ms by default) includes store lookup.
  Absence or expiry before dispatch returns `{:error, :unavailable}`. A
  dispatched request without its reply returns `{:error, :result_unconfirmed}`.
  Check `status/2` with the same ID when the store is reachable.
  """
  @spec cancel(server(), String.t(), keyword()) ::
          {:ok, Job.t()} | {:error, :not_found | :unavailable | :result_unconfirmed}
  def cancel(jobs, id, opts \\ []) do
    timeout = CallTimeout.from_opts!(opts, "Jobs.cancel")
    ServerCall.call(jobs, {:cancel, id}, timeout, :result_unconfirmed)
  end

  @doc """
  Queued, running and retained finished jobs, newest first, as `{:ok, jobs}`.
  Returns `{:error, :unavailable}` if the store does not reply within five seconds.
  """
  @spec list(server()) :: {:ok, [Job.t()]} | {:error, :unavailable}
  def list(jobs), do: list(jobs, [])

  @doc """
  List queued, running and retained finished jobs, newest by `started_at` first.
  Filter by one `:status` and use a non-negative `:limit` to cap the number
  of matching jobs. Both options are optional. Jobs with identical start
  times have no guaranteed relative order.

  The store filters before replying, locally and across nodes. The reply
  follows `list/1`.
  """
  @spec list(server(), status: Job.volatile_status(), limit: non_neg_integer()) ::
          {:ok, [Job.t()]} | {:error, :unavailable}
  def list(jobs, opts) do
    validate_opts!(opts, "Jobs.list", [:status, :limit])

    Enum.each(opts, fn
      {:status, status}
      when status in [:queued, :running, :succeeded, :failed, :timeout, :cancelled] ->
        :ok

      {:limit, limit} when is_integer(limit) and limit >= 0 ->
        :ok

      {key, _} ->
        raise ArgumentError, "invalid Jobs.list option: #{inspect(key)}"
    end)

    ServerCall.call(jobs, {:list, opts[:status], opts[:limit]}, 5_000, :unavailable)
  end

  # ---------------------------------------------------------------------------
  # Tools
  # ---------------------------------------------------------------------------

  @doc """
  Turn a tool into one that runs in the background.

  The tool name must be valid UTF-8 when building the wrapper.
  Set `takes_ctx` on `ExAgent.Tool.new/1`. With `true` the callback takes
  context and arguments. With `false` it takes only the arguments. An
  invalid callback or flag raises `ArgumentError`.
  The returned tool keeps the name and argument schema; its description says
  that it returns a job id. Options: `:jobs` (required), `:timeout` (defaults to
  the tool's own `timeout`, then to the store's) and `:notify`, a
  `fn job, ctx -> ... end` called when the job finishes (or times out) with the
  run context of the call that started it, minus its message history. Use
  `notify_server/2` there to continue a Server conversation, or leave `:notify`
  at `nil` for query-only delivery. Exclusive tools are
  rejected: jobs run concurrently, so their effects could not be serialized.
  Tools declared with `requires_deferral: true` are rejected too: a job runs
  outside any continuation, so it has no inbox to receive the deferred result.

  The store receives a notification closure whose context already has an
  empty `:messages` field. A context-aware tool still receives its original
  context. A tool taking only arguments carries those arguments to the job.
  The job checks the original `:result_schema` before shortening its result
  for status queries. The submission tool returns the job receipt.
  """
  @spec background(Tool.t(), keyword()) :: Tool.t()
  def background(%Tool{concurrency: :exclusive}, _opts),
    do: raise(ArgumentError, "exclusive tools cannot run in the background")

  def background(%Tool{result_mode: :multimodal}, _opts),
    do: raise(ArgumentError, "background tools require result_mode: :json")

  def background(%Tool{requires_deferral: true}, _opts),
    do:
      raise(
        ArgumentError,
        "tools with requires_deferral: true cannot run in the background: the job has no continuation inbox"
      )

  def background(%Tool{kind: :function, delegation: nil} = tool, opts) do
    validate_opts!(opts, "Jobs.background", [:jobs, :notify, :timeout])
    jobs = Keyword.fetch!(opts, :jobs)
    {notify, timeout} = tool_options(opts)
    timeout = timeout || checked_timeout!(tool.timeout)
    validate_name!(tool.name)

    if Tool.validate_callable(tool) != :ok do
      raise ArgumentError,
            "Jobs.background expects call/2 with takes_ctx: true or call/1 with takes_ctx: false"
    end

    tool = prepare_background_result!(tool)

    %{
      tool
      | description: String.trim("#{tool.description} #{background_note()}"),
        takes_ctx: true,
        timeout: nil,
        call: fn ctx, args ->
          start_from_tool(
            jobs,
            tool.name,
            background_call(tool, ctx, args),
            notify,
            ctx,
            timeout
          )
        end,
        prepared_validator: nil,
        result_schema: nil,
        prepared_result_validator: nil
    }
  end

  def background(%Tool{}, _opts),
    do: raise(ArgumentError, "only local function tools can run in the background")

  @doc """
  A tool that runs `agent` in the background on the prompt the model gives it.
  The `:name` must be valid UTF-8 when building the tool.

  Options: `:jobs`, `:name`, `:description` and `:agent` (required); `:run_opts`,
  a keyword list or `fn ctx -> keyword end` passed to `ExAgent.run/3`;
  `:timeout`; and `:notify`, as in `background/2`. The job result is the agent's
  output. If the agent pauses for approval, the job finishes with `:failed`.
  The host can review and resume the pending continuation using the store and
  ID in `:run_opts`. The sub-agent's usage is its own, not the parent run's.
  Static run options must be a keyword list with known, unique keys and valid
  message history. Invalid static options raise `ArgumentError` when building
  the tool. If the function returns invalid options, the tool reports
  `"not_started"` before submitting a job. The child checks its deadline and
  execution limits when it runs.
  """
  @spec agent_tool(keyword()) :: Tool.t()
  def agent_tool(opts) do
    validate_opts!(opts, "Jobs.agent_tool", [
      :jobs,
      :name,
      :description,
      :agent,
      :run_opts,
      :notify,
      :timeout
    ])

    jobs = Keyword.fetch!(opts, :jobs)
    name = Keyword.fetch!(opts, :name)
    agent = Keyword.fetch!(opts, :agent)
    run_opts = Keyword.get(opts, :run_opts, [])
    {notify, timeout} = tool_options(opts)

    unless Keyword.keyword?(run_opts) or is_function(run_opts, 1),
      do: raise(ArgumentError, "run_opts must be a keyword list or a one-argument function")

    if is_list(run_opts), do: ExAgent.run_options!(run_opts)
    validate_name!(name)

    Tool.new(
      name: name,
      description: String.trim("#{Keyword.fetch!(opts, :description)} #{background_note()}"),
      parameters_json_schema: %{
        "type" => "object",
        "properties" => %{
          "prompt" => %{"type" => "string", "description" => "Complete task for the agent."}
        },
        "required" => ["prompt"],
        "additionalProperties" => false
      },
      call:
        Tool.JSON.with_string_keys(fn ctx, %{"prompt" => prompt} ->
          run_opts =
            if is_function(run_opts, 1), do: checked_run_options(run_opts.(ctx)), else: run_opts

          if is_list(run_opts) do
            work = fn -> run_background_agent(agent, prompt, run_opts) end
            start_from_tool(jobs, name, work, notify, ctx, timeout)
          else
            %{
              "status" => "not_started",
              "message" => "Ask the host to correct the background agent's run options."
            }
          end
        end)
    )
  end

  @doc """
  Tools that let the model follow its jobs: `job_status`, `wait_job` and
  `cancel_job`. Option `:max_wait_seconds` caps one `wait_job` call, in seconds
  (default `60`); that tool's timeout is set accordingly. `wait_job` observes
  the job with its configured completion delivery still in effect.

  Both backends project a confirmed query as a JSON object with `"job_id"`,
  `"name"` and `"status"`. It includes `"result"`, `"error"` and
  `"notification"` when the snapshot has those fields. Without a confirmed
  snapshot the object has `"job_id"`, `"status": "unknown"`, a stable
  `"code"` (for example `"not_found"`, `"unavailable"` or `"timeout"`)
  and a bounded diagnostic `"message"`.
  """
  @spec tools(server(), keyword()) :: [Tool.t()]
  def tools(jobs, opts \\ []) do
    query_tools(&status(jobs, &1), &wait(jobs, &1, &2), opts) ++
      [
        Tool.new(
          name: "cancel_job",
          description: "Stop a running background job.",
          parameters_json_schema: object(%{"job_id" => id_schema()}, ["job_id"]),
          takes_ctx: false,
          call:
            Tool.JSON.with_string_keys(fn %{"job_id" => id} ->
              report(cancel(jobs, id), id)
            end)
        )
      ]
  end

  defp id_schema,
    do: %{"type" => "string", "description" => "Job id returned by the submission tool."}

  @doc false
  def query_tools(status, wait, opts) do
    validate_opts!(opts, "Jobs.tools", [:max_wait_seconds])
    max_wait_seconds = Keyword.get(opts, :max_wait_seconds, 60)

    max_seconds = div(@max_wait_ms, 1_000)

    unless is_integer(max_wait_seconds) and max_wait_seconds in 1..max_seconds,
      do: raise(ArgumentError, "max_wait_seconds must be between 1 and #{max_seconds} seconds")

    id_schema = id_schema()

    [
      Tool.new(
        name: "job_status",
        description: "Get the status of a background job, and its result once finished.",
        parameters_json_schema: object(%{"job_id" => id_schema}, ["job_id"]),
        takes_ctx: false,
        call:
          Tool.JSON.with_string_keys(fn %{"job_id" => id} ->
            query_report(status.(id), id)
          end)
      ),
      Tool.new(
        name: "wait_job",
        description:
          "Wait for a background job to finish, up to the given seconds " <>
            "(at most #{max_wait_seconds}), then return its status and result.",
        parameters_json_schema:
          object(
            %{
              "job_id" => id_schema,
              "seconds" => %{"type" => "integer", "minimum" => 1, "maximum" => max_wait_seconds}
            },
            ["job_id", "seconds"]
          ),
        takes_ctx: false,
        timeout: max_wait_seconds * 1_000 + @wait_call_slack,
        call:
          Tool.JSON.with_string_keys(fn %{"job_id" => id, "seconds" => seconds} ->
            seconds = seconds |> trunc() |> max(1) |> min(max_wait_seconds)
            query_report(wait.(id, seconds * 1_000), id)
          end)
      )
    ]
  end

  @doc """
  Submit a finished volatile job as a new turn in a Server conversation. On admission,
  returns `:ok`. Subscribers can match the turn's `request_id` to `job.id` on
  the conversation topic. A volatile job with status `:running` or `:queued` returns
  `{:error, :job_running}` before contacting the Server. Use a fresh terminal
  snapshot from `status/2`, `wait/3` or the completion callback. Its stable
  notification key expires one day after completion. Use `notification_key/1`
  with `ExAgent.Server.receipt/2` after a lost acknowledgement.

  Admission errors such as `{:error, :queue_full}` are returned directly, as
  are the replies of `ExAgent.Server.send_message/3` without a confirmed receipt:
  `{:error, :unavailable}` when no Server process exists, and
  `{:error, {:delivery_unconfirmed, job.id}}` when admission cannot be
  confirmed. The Server may then still process the message. Check the receipt,
  conversation history or observed events before retrying. The finished job remains
  available under its retention policy.

  A durable snapshot returns `{:error, {:unsupported, :durable_notification}}`.
  Use `ExAgent.Jobs.Durable.wake/2` for delivery through the durable receipt.
  """
  @spec notify_server(GenServer.server(), Job.t()) :: :ok | {:error, term()}
  def notify_server(_server, %Job{backend: :durable}),
    do: {:error, {:unsupported, :durable_notification}}

  def notify_server(_server, %Job{status: s}) when s in [:queued, :running],
    do: {:error, :job_running}

  def notify_server(server, %Job{backend: :volatile} = job),
    do: deliver_notice(server, job_notice(job), notification_key(job))

  @doc """
  The admission key for a finished volatile snapshot, or `nil` without a
  finish timestamp. Use `ExAgent.Jobs.Durable.notification_key/2` for durable jobs.
  """
  @spec notification_key(Job.t()) :: ExAgent.Server.admission_key() | nil
  def notification_key(%Job{backend: :volatile, id: id, finished_at: %DateTime{} = at}),
    do: ExAgent.Server.Admission.job_key(id, DateTime.to_unix(at, :millisecond))

  def notification_key(%Job{}), do: nil

  @doc false
  def deliver_notice(server, notice, key \\ nil)

  def deliver_notice(server, %JobNotice{follow_up: topic} = notice, {:follow_up, store, opts})
      when is_binary(topic),
      do: ExAgent.Server.send_follow_up(server, store, notice, opts)

  def deliver_notice(server, %JobNotice{} = notice, key) do
    opts =
      if key,
        do: [request_id: notice.job_id, idempotency_key: key],
        else: [request_id: notice.job_id]

    case ExAgent.Server.send_message(server, notice, opts) do
      {:ok, _receipt} -> :ok
      {:error, _} = error -> error
    end
  end

  @doc """
  Format the host metadata of a finished volatile job for display, or a running
  snapshot as progress. `notify_server/2` submits a typed
  `ExAgent.Message.Part.JobNotice` and the model uses the scope-bound
  `job_status` or `wait_job` tool to read any result or failure diagnostic.
  """
  @spec notification(Job.t()) :: String.t()
  def notification(%Job{status: :running} = job),
    do: "Background job #{job.id} (#{job.name}) is running."

  def notification(%Job{backend: :volatile, status: :queued} = job),
    do: "Background job #{job.id} (#{job.name}) is queued."

  def notification(%Job{} = job), do: JobNotice.text(job_notice(job))

  defp job_notice(%Job{} = job),
    do: %JobNotice{job_id: job.id, tool_name: job.name, status: job.status}

  defp background_note,
    do:
      "Runs in the background: returns a job id at once; get the result later " <>
        "with job_status or wait_job."

  defp validate_opts!(opts, caller, keys) do
    unless Keyword.keyword?(opts),
      do: raise(ArgumentError, "#{caller} options must be a keyword list")

    case Keyword.validate(opts, keys) do
      {:ok, _} ->
        :ok

      {:error, invalid} ->
        raise ArgumentError, "unknown or duplicate #{caller} options: #{inspect(invalid)}"
    end
  end

  defp validate_name!(name) do
    unless is_binary(name) and String.valid?(name),
      do: raise(ArgumentError, "job name must be a valid UTF-8 string")
  end

  defp tool_options(opts) do
    notify = Keyword.get(opts, :notify)
    timeout = checked_timeout!(Keyword.get(opts, :timeout))

    unless is_nil(notify) or is_function(notify, 2),
      do: raise(ArgumentError, "notify must be a two-argument function (job, ctx)")

    {notify, timeout}
  end

  defp checked_timeout!(nil), do: nil
  defp checked_timeout!(timeout) when timeout in 1..@max_timeout_ms, do: timeout

  defp checked_timeout!(_),
    do: raise(ArgumentError, "timeout must be between 1 and #{@max_timeout_ms} milliseconds")

  defp start_from_tool(jobs, name, fun, notify, ctx, timeout) do
    # The job store keeps this until the job ends; the history is not needed to
    # route a notification.
    notify =
      if notify do
        notify_ctx = %{ctx | messages: []}
        fn job -> notify.(job, notify_ctx) end
      end

    case submit(jobs, {:start, new_id(), name, fun, notify, timeout}) do
      {:ok, %Job{status: :queued} = job} ->
        observe_start(ctx, job)

        %{
          "job_id" => job.id,
          "status" => "queued",
          "message" =>
            "Queued for background execution. Use job_status or wait_job with this job_id."
        }

      {:ok, job} ->
        observe_start(ctx, job)

        %{
          "job_id" => job.id,
          "status" => "running",
          "message" =>
            "Started in the background. Continue with other work; use job_status " <>
              "or wait_job with this job_id to get the result."
        }

      {:error, :busy} ->
        %{
          "status" => "not_started",
          "message" =>
            "No background capacity was available. Try again after a job or completion notification finishes."
        }

      {:error, :unavailable} ->
        %{
          "status" => "not_started",
          "message" => "Background jobs are unavailable right now. Try again later."
        }

      {:error, {:delivery_unconfirmed, id}} ->
        %{
          "job_id" => id,
          "status" => "unknown",
          "message" =>
            "Job submission was not confirmed. It may still run. Check job_status with this job_id before taking further action. Avoid submitting the work again."
        }
    end
  end

  defp observe_start(%RunContext{events: %{sink: sink}} = ctx, job) when is_function(sink, 1) do
    Run.deliver(
      sink,
      RunEvent.new(:job_started,
        run_id: ctx.run_id,
        root_run_id: ctx.root_run_id,
        parent_run_id: ctx.parent_run_id,
        data: %{job_id: job.id, tool: job.name}
      )
    )
  end

  defp observe_start(_ctx, _job), do: :ok

  defp new_id, do: "job_" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

  defp submit(jobs, {command, id, _, _, _, _} = request)
       when command in [:start, :start_with_id],
       do: ServerCall.call(jobs, request, 5_000, {:delivery_unconfirmed, id})

  defp prepare_background_result!(%Tool{result_schema: nil} = tool), do: tool

  defp prepare_background_result!(tool) do
    case Tool.prepare(tool) do
      {:ok, prepared} -> prepared
      {:error, _} -> raise ArgumentError, "Jobs.background expects valid tool schemas"
    end
  end

  defp background_call(%Tool{takes_ctx: true, call: call} = tool, ctx, args),
    do: fn -> validate_background_result(tool, call.(ctx, args)) end

  defp background_call(%Tool{call: call} = tool, _ctx, args),
    do: fn -> validate_background_result(tool, call.(args)) end

  defp validate_background_result(%Tool{result_schema: nil}, result), do: result

  defp validate_background_result(tool, result) do
    case Tool.Result.normalize(result) do
      {:ok, value, _usage} ->
        case Tool.checked_result_data(tool, value) do
          {:ok, data} -> {:ok, data}
          {:error, _} -> {:tool_error, Tool.Result.schema_error()}
        end

      _ ->
        result
    end
  end

  defp checked_run_options(opts) do
    ExAgent.run_options!(opts)
  rescue
    ArgumentError -> :invalid
  end

  defp run_background_agent(agent, prompt, run_opts) do
    case ExAgent.run(agent, prompt, run_opts) do
      {:ok, %{status: :paused, usage: usage}} ->
        {:tool_error,
         "The background agent paused for approval. Ask the host to review and resume its persisted continuation. Do not submit the job again.",
         usage}

      {:ok, result} ->
        {:ok, result.output, result.usage}

      {:error, _} = error ->
        error
    end
  end

  defp report({:ok, %Job{} = job}, _id) do
    %{
      "job_id" => job.id,
      "name" => job.name,
      "status" => Atom.to_string(job.status),
      "usage_status" => Atom.to_string(job.usage_status),
      "cost_status" => Atom.to_string(job.cost_status),
      "cost_cents" => job.cost_cents
    }
    |> put_present("usage", job.usage && Usage.to_map(job.usage))
    |> put_present("result", job.result)
    |> put_present("error", job.error)
    |> put_present("notification", job.notification)
  end

  defp report({:error, reason}, id) when reason in [:not_found, :unavailable],
    do: %{
      "job_id" => id,
      "status" => "unknown",
      "error" => Map.fetch!(@query_messages, reason)
    }

  defp report({:error, :result_unconfirmed}, id),
    do: %{
      "job_id" => id,
      "status" => "unknown",
      "error" => "Cancellation was not confirmed. Check job_status with this job_id."
    }

  defp query_report({:error, {:store_option_required, :segments, true}}, id) do
    query_report({:error, :store_option_required}, id)
    |> Map.merge(%{"option" => "segments", "required" => true})
  end

  defp query_report({:error, {:unsupported_store_format, _, _, _}}, id),
    do: query_report({:error, :unsupported_store_format}, id)

  defp query_report({:error, reason}, id) do
    code = if is_map_key(@query_messages, reason), do: reason, else: :unavailable

    %{
      "job_id" => id,
      "status" => "unknown",
      "code" => Atom.to_string(code),
      "message" => Map.fetch!(@query_messages, code)
    }
  end

  defp query_report({:ok, %Job{}} = result, id), do: report(result, id)

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp object(properties, required),
    do: %{
      "type" => "object",
      "properties" => properties,
      "required" => required,
      "additionalProperties" => false
    }

  # ---------------------------------------------------------------------------
  # Server
  # ---------------------------------------------------------------------------

  @impl true
  def init({name, opts}) do
    {:ok, sup} = Task.Supervisor.start_link()
    :ok = ExAgent.Runtime.Index.register(:jobs, opts[:namespace], nil)

    opts =
      Keyword.put_new_lazy(opts, :store_label, fn ->
        case name do
          nil -> inspect(self())
          atom when is_atom(atom) -> Atom.to_string(atom)
          registration -> inspect(registration)
        end
      end)

    {:ok,
     %State{
       sup: sup,
       opts: Map.new(opts),
       jobs: %{},
       # task ref => {id, task, {:deadline, expired_flag}, notify, started_monotonic}
       running: %{},
       notices: %{},
       exec_watchers: %{},
       finished: :queue.new(),
       waiters: %{}
     }}
  end

  @impl true
  def format_status(%{state: state} = status) do
    ExAgent.Runtime.format_status(status, %{
      running: map_size(state.running),
      queued: map_size(state.queued),
      max_queued: state.opts.max_queued,
      finished: :queue.len(state.finished),
      results: :redacted
    })
  end

  @impl true
  def handle_call({:runtime_info, _, _}, _from, state) do
    jobs = for {_id, job} <- state.jobs, do: Map.take(job, [:id, :name, :status, :started_at])

    {:reply,
     {:ok,
      %{
        version: 1,
        kind: :jobs,
        running: map_size(state.running),
        max_running: state.opts.max_running,
        queued: map_size(state.queued),
        max_queued: state.opts.max_queued,
        finished: :queue.len(state.finished),
        jobs: jobs,
        process: ExAgent.Runtime.process_stats()
      }}, state}
  end

  def handle_call(
        {:start_watched, :start_with_id, id, _, _, _, watcher, token, _bind},
        _from,
        state
      )
      when is_map_key(state.jobs, id) do
    send(watcher, {:exagent_job_rejected, token, :job_id_in_use})
    {:reply, {:error, :job_id_in_use}, state}
  end

  def handle_call(
        {:start_watched, _command, id, name, fun, timeout, watcher, token, bind},
        _from,
        state
      ) do
    case admit_job(state, id, name, fun, nil, timeout, bind) do
      {:reply, {:ok, job}, state} ->
        monitor = Process.monitor(watcher, tag: {:job_exec_watcher_down, id})
        {:reply, {:ok, job}, put_in(state.exec_watchers[id], {watcher, monitor, token})}

      {:reply, {:error, reason}, _} = refusal ->
        send(watcher, {:exagent_job_rejected, token, reason})
        refusal
    end
  end

  def handle_call({:start_with_id, id, _, _, _, _}, _from, state) when is_map_key(state.jobs, id),
    do: {:reply, {:error, :job_id_in_use}, state}

  def handle_call({:start_with_id, id, name, fun, notify, timeout}, from, state),
    do: handle_call({:start, id, name, fun, notify, timeout}, from, state)

  def handle_call({:start, id, name, fun, notify, timeout}, _from, state),
    do: admit_job(state, id, name, fun, notify, timeout, nil)

  def handle_call({:status, id}, _from, state), do: {:reply, fetch(state, id), state}

  def handle_call({:erase_job, id}, _from, state) do
    cond do
      match?(%Job{status: s} when s in [:queued, :running], state.jobs[id]) ->
        {:reply, {:retained, :active_job}, state}

      Enum.any?(state.notices, fn {_, job_id} -> job_id == id end) ->
        {:reply, {:retained, :job_delivery_unconfirmed}, state}

      true ->
        {:reply, :deleted,
         %{
           state
           | jobs: Map.delete(state.jobs, id),
             finished: :queue.filter(&(&1 != id), state.finished)
         }}
    end
  end

  def handle_call({:wait, id, timeout, deadline}, {pid, _} = from, state) do
    timeout =
      if is_integer(deadline) and node(pid) == node() do
        remaining = deadline - @wait_call_slack - System.monotonic_time(:millisecond)
        min(timeout, max(0, remaining))
      else
        timeout
      end

    case fetch(state, id) do
      {:ok, %Job{status: s}} when s in [:queued, :running] and timeout > 0 ->
        monitor = Process.monitor(pid, tag: {:job_waiter_down, id})
        timer = Process.send_after(self(), {:wait_expired, id, from}, timeout)
        {:noreply, update_in(state.waiters[id], &[{from, timer, monitor, deadline} | &1 || []])}

      reply ->
        {:reply, reply, state}
    end
  end

  def handle_call({:cancel, id}, _from, state) when is_map_key(state.queued, id) do
    state = end_queued(state, id, :cancelled)
    {:reply, fetch(state, id), state}
  end

  def handle_call({:cancel, id}, _from, state) do
    case Enum.find(state.running, fn {_ref, entry} -> elem(entry, 0) == id end) do
      {ref, {_id, task, _timer, _notify, _started} = entry} ->
        state = stop(state, ref, entry, task, :cancelled, "Cancelled.", false)
        {:reply, fetch(state, id), dispatch_next(state)}

      nil ->
        {:reply, fetch(state, id), state}
    end
  end

  def handle_call({:list, _status, 0}, _from, state), do: {:reply, {:ok, []}, state}

  def handle_call({:list, status, limit}, _from, state) do
    jobs =
      state.jobs
      |> Map.values()
      |> filter_status(status)
      |> Enum.sort_by(& &1.started_at, {:desc, DateTime})
      |> limit_jobs(limit)

    {:reply, {:ok, jobs}, state}
  end

  # A request from another release or a direct call must not stop the store
  # and its running jobs.
  def handle_call(_request, _from, state), do: {:reply, {:error, :unsupported_request}, state}

  defp filter_status(jobs, nil), do: jobs
  defp filter_status(jobs, status), do: Enum.filter(jobs, &(&1.status == status))

  defp limit_jobs(jobs, nil), do: jobs
  defp limit_jobs(jobs, limit), do: Enum.take(jobs, limit)

  @impl true
  def handle_info({ref, outcome}, state) when is_map_key(state.running, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, dispatch_next(complete(state, ref, Map.fetch!(state.running, ref), outcome))}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state)
      when is_map_key(state.running, ref) do
    entry = Map.fetch!(state.running, ref)
    {:noreply, dispatch_next(finish_exit(state, ref, entry, reason))}
  end

  def handle_info({:job_notice_down, ref, :process, _pid, _reason}, %{notices: notices} = state)
      when is_map_key(notices, ref),
      do: {:noreply, %{state | notices: Map.delete(notices, ref)}}

  def handle_info(
        {{:job_exec_watcher_down, id}, monitor, :process, _pid, reason},
        state
      ) do
    case Map.fetch(state.exec_watchers, id) do
      {:ok, {_watcher, ^monitor, _token}} ->
        state = %{state | exec_watchers: Map.delete(state.exec_watchers, id)}

        if Map.has_key?(state.queued, id) do
          # A retired watcher may already be gone when a delayed submission arrives.
          outcome = if reason == :normal, do: :actor_stopped, else: :watcher_down
          {:noreply, end_queued(state, id, outcome)}
        else
          {:noreply, state}
        end

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:retire_queued_job, id, token}, state) when is_map_key(state.queued, id) do
    case state.exec_watchers[id] do
      {_, _, ^token} -> {:noreply, end_queued(state, id, :actor_stopped)}
      _ -> {:noreply, state}
    end
  end

  # A dispatch or terminal transition can precede the ownership notification.
  def handle_info({:retire_queued_job, _id, _token}, state), do: {:noreply, state}

  def handle_info({:timeout, timer, {:queued_job, id}}, state) do
    case state.queued[id] do
      %{timer: ^timer} -> {:noreply, end_queued(state, id, :timeout)}
      _ -> {:noreply, state}
    end
  end

  def handle_info({:wait_expired, id, from}, state) do
    case Map.get(state.waiters, id, []) |> List.keytake(from, 0) do
      {waiter, rest} ->
        reply_waiter(waiter, fetch(state, id))
        {:noreply, put_waiters(state, id, rest)}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({{:job_waiter_down, id}, monitor, :process, _pid, _reason}, state) do
    case List.keytake(Map.get(state.waiters, id, []), monitor, 2) do
      {waiter, rest} ->
        Process.cancel_timer(elem(waiter, 1))
        {:noreply, put_waiters(state, id, rest)}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp admit_job(state, id, name, fun, notify, timeout, bind) do
    full = map_size(state.running) >= state.opts.max_running
    notices_full = state.reserved_notices + map_size(state.notices) >= state.opts.max_running

    if Map.has_key?(state.jobs, id) or (notify != nil and notices_full) or
         (full and map_size(state.queued) >= state.opts.max_queued) do
      {:reply, {:error, :busy}, state}
    else
      status = if full, do: :queued, else: :running
      record_job(state, id, name, fun, notify, timeout, bind, status)
    end
  end

  defp record_job(state, id, name, fun, notify, timeout, bind, status) do
    started = System.monotonic_time()
    system_time = System.system_time()
    deadline = System.monotonic_time(:millisecond) + (timeout || state.opts.timeout)

    job = %Job{
      id: id,
      name: detach(name),
      status: status,
      started_at: DateTime.from_unix!(system_time, :native)
    }

    state = put_in(state.jobs[id], job)
    state = if notify, do: %{state | reserved_notices: state.reserved_notices + 1}, else: state
    work = %{fun: fun, notify: notify, bind: bind, deadline: deadline, started: started}

    state =
      case status do
        :running ->
          launch(state, id, work)

        :queued ->
          timer = :erlang.start_timer(deadline, self(), {:queued_job, id}, abs: true)

          %{
            state
            | queued: Map.put(state.queued, id, Map.put(work, :timer, timer)),
              queue: :queue.in(id, state.queue)
          }
      end

    ExAgent.Telemetry.execute([:job, :start], %{system_time: system_time}, %{
      job_id: id,
      name: job.name
    })

    if status == :queued do
      depth = map_size(state.queued)

      ExAgent.Telemetry.execute([:job, :enqueue], %{count: 1, depth: depth}, %{
        job_id: id,
        name: job.name
      })

      queue_depth(depth, state)
    end

    {:reply, {:ok, job}, state}
  end

  defp launch(state, id, work) do
    {task, mark} = start_task(state.sup, work, state.opts.max_result_bytes)

    put_in(state.running[task.ref], {id, task, mark, work.notify, work.started})
  end

  defp dispatch_next(state) when map_size(state.queued) == 0, do: state

  defp dispatch_next(state) do
    {{:value, id}, queue} = :queue.out(state.queue)
    work = Map.fetch!(state.queued, id)
    state = %{state | queue: queue}

    if System.monotonic_time(:millisecond) >= work.deadline do
      state |> finish_queued(id, work, :timeout) |> dispatch_next()
    else
      state = dequeue(state, id, work, :running)
      launch(put_in(state.jobs[id].status, :running), id, work)
    end
  end

  defp end_queued(state, id, reason) do
    work = Map.fetch!(state.queued, id)
    reason = if System.monotonic_time(:millisecond) >= work.deadline, do: :timeout, else: reason
    finish_queued(%{state | queue: :queue.delete(id, state.queue)}, id, work, reason)
  end

  defp finish_queued(state, id, work, reason) do
    state = dequeue(state, id, work, reason)

    {status, message, diagnostic} =
      case reason do
        :cancelled ->
          {:cancelled, "Cancelled.", nil}

        :timeout ->
          {:timeout, "Timed out before execution.", nil}

        :actor_stopped ->
          {:cancelled, "Owning actor stopped before execution.",
           %{type: "actor_stopped", effect: :not_started}}

        :watcher_down ->
          {:cancelled, "Execution watcher exited before execution.", nil}
      end

    state = put_in(state.jobs[id].diagnostic, diagnostic)

    finish_job(
      state,
      id,
      work.notify,
      work.started,
      status,
      nil,
      message,
      status == :timeout,
      nil
    )
  end

  defp dequeue(state, id, work, reason) do
    Process.cancel_timer(work.timer)
    queued = Map.delete(state.queued, id)
    depth = map_size(queued)

    ExAgent.Telemetry.execute(
      [:job, :dequeue],
      %{duration: System.monotonic_time() - work.started, depth: depth},
      %{job_id: id, name: state.jobs[id].name, reason: reason}
    )

    queue_depth(depth, state)
    %{state | queued: queued}
  end

  defp queue_depth(depth, state),
    do:
      ExAgent.Telemetry.execute([:job, :queue_depth], %{depth: depth}, %{
        store: self(),
        store_label: state.opts.store_label
      })

  defp start_task(sup, %{fun: fun, deadline: deadline, bind: bind} = work, max) do
    owner = self()
    expired = :atomics.new(1, [])
    # Only FIFO admissions have a timer. Preserve direct admissions' original diagnostic.
    refused = if Map.has_key?(work, :timer), do: :actor_stopped_before_start, else: :actor_stopped

    task =
      Task.Supervisor.async_nolink(sup, fn ->
        worker = self()
        ready = make_ref()
        spawn(fn -> watch_task(owner, worker, ready, deadline, expired) end)

        receive do: (^ready -> :ok)

        cond do
          bind != nil and bind.({worker, expired}) == :actor_stopped ->
            refused

          System.monotonic_time(:millisecond) >= deadline ->
            :timeout

          true ->
            result = outcome(fun, max)
            if System.monotonic_time(:millisecond) < deadline, do: result, else: :timeout
        end
      end)

    {task, {:deadline, expired}}
  end

  defp watch_task(owner, worker, ready, deadline, expired) do
    owner_ref = Process.monitor(owner)
    worker_ref = Process.monitor(worker)
    send(worker, ready)

    receive do
      {:DOWN, ^owner_ref, :process, ^owner, _} -> Process.exit(worker, :kill)
      {:DOWN, ^worker_ref, :process, ^worker, _} -> :ok
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        :atomics.compare_exchange(expired, 1, 0, 1)
        Process.exit(worker, :kill)
    end
  end

  # A job that ended just before being stopped keeps its real outcome.
  defp stop(state, ref, entry, task, status, message, notify?) do
    case Task.shutdown(task, :brutal_kill) do
      {:ok, outcome} ->
        complete(state, ref, entry, outcome)

      {:exit, reason} ->
        finish_exit(state, ref, entry, reason)

      nil ->
        case interruption(entry) do
          nil -> finish(state, ref, entry, status, nil, message, notify?)
          reason -> complete(state, ref, entry, reason)
        end
    end
  end

  defp finish_exit(state, ref, entry, reason) do
    if stopped = reason == :killed && interruption(entry),
      do: complete(state, ref, entry, stopped),
      else: finish(state, ref, entry, :failed, nil, exit_message(reason), true)
  end

  defp interruption({_id, _task, {:deadline, mark}, _notify, _started}) do
    case :atomics.get(mark, 1) do
      0 -> nil
      1 -> :timeout
      2 -> :actor_stopped
    end
  end

  defp complete(state, ref, entry, :actor_stopped) do
    id = elem(entry, 0)
    state = put_in(state.jobs[id].diagnostic, %{type: "actor_stopped", effect: :unknown})

    finish(
      state,
      ref,
      entry,
      :cancelled,
      nil,
      "Owning actor stopped. Effects are unknown.",
      false
    )
  end

  defp complete(state, ref, entry, :actor_stopped_before_start) do
    id = elem(entry, 0)
    state = put_in(state.jobs[id].diagnostic, %{type: "actor_stopped", effect: :not_started})
    finish(state, ref, entry, :cancelled, nil, "Owning actor stopped before execution.", false)
  end

  defp complete(state, ref, entry, :timeout),
    do: finish(state, ref, entry, :timeout, nil, "Timed out.", true)

  defp complete(state, ref, entry, {:ok, text, usage}),
    do: finish(state, ref, entry, :succeeded, text, nil, true, usage)

  defp complete(state, ref, entry, {:error, message, usage}),
    do: finish(state, ref, entry, :failed, nil, message, true, usage)

  defp complete(state, ref, entry, {:error, message}),
    do: finish(state, ref, entry, :failed, nil, message, true)

  # Runs in the job process: user code and result encoding can fail or be slow
  # there without touching the store, which only receives bounded text.
  defp outcome(fun, max) do
    result = Tool.Result.normalize(fun.())
    usage = job_usage(result)

    case normalize(result) do
      {:ok, nil} -> {:ok, nil, usage}
      {:ok, value} -> {:ok, result_text(value, max), usage}
      {:error, message} -> {:error, message, usage}
    end
  rescue
    retry in ExAgent.ModelRetry -> {:error, error_message(retry.message)}
    exception -> {:error, interrupted_message("raised " <> Atom.to_string(exception.__struct__))}
  catch
    :exit, reason -> {:error, exit_message(reason)}
    :throw, _ -> {:error, interrupted_message("throw")}
  end

  defp job_usage({_, _, %Usage{} = usage}), do: qualified_usage(usage)
  defp job_usage({_, %ExAgent.RunError{partial: %{usage: usage}}}), do: qualified_usage(usage)
  defp job_usage(_), do: nil

  defp qualified_usage(%Usage{} = usage) do
    if Usage.validate(usage) == :ok,
      do: usage |> Usage.qualify() |> Usage.for_export() |> ExAgent.Retention.usage() |> elem(0)
  end

  defp qualified_usage(_), do: nil

  defp finish(
         state,
         ref,
         {id, _task, _deadline, notify, started},
         status,
         text,
         error,
         notify?,
         usage \\ nil
       ) do
    state = %{state | running: Map.delete(state.running, ref)}
    finish_job(state, id, notify, started, status, text, error, notify?, usage)
  end

  defp finish_job(state, id, notify, started, status, text, error, notify?, usage) do
    job = %{
      Map.fetch!(state.jobs, id)
      | status: status,
        finished_at: DateTime.from_unix!(System.system_time(), :native),
        result: detach(text),
        error: detach(error)
    }

    job = Job.with_accounting(job, usage)

    ExAgent.Telemetry.execute(
      [:job, :stop],
      %{duration: System.monotonic_time() - started},
      Map.merge(
        %{job_id: id, name: job.name, status: status},
        ExAgent.UsageCoverage.telemetry(job)
      )
    )

    {waiters, all_waiters} = Map.pop(state.waiters, id, [])
    Enum.each(waiters, &reply_waiter(&1, {:ok, job}))

    state =
      if notify? and not is_nil(notify),
        do: start_notice(state, notify, job),
        else: state

    {exec_watcher, exec_watchers} = Map.pop(state.exec_watchers, id)
    notify_exec_watcher(exec_watcher, job)

    capacity = map_size(state.running) + map_size(state.queued) + state.opts.max_finished

    {jobs, finished} =
      retain(Map.put(state.jobs, id, job), :queue.in(id, state.finished), capacity)

    %{
      state
      | jobs: jobs,
        finished: finished,
        reserved_notices:
          if(notify, do: state.reserved_notices - 1, else: state.reserved_notices),
        exec_watchers: exec_watchers,
        waiters: all_waiters
    }
  end

  defp notify_exec_watcher(nil, _job), do: :ok

  defp notify_exec_watcher({watcher, monitor, token}, job) do
    Process.demonitor(monitor, [:flush])
    send(watcher, {:exagent_job_terminal, token, job})
  end

  defp start_notice(state, notify, job) do
    case Task.Supervisor.start_child(state.sup, fn -> notify.(job) end) do
      {:ok, pid} ->
        ref = Process.monitor(pid, tag: :job_notice_down)
        put_in(state.notices[ref], job.id)

      {:error, _reason} ->
        state
    end
  end

  defp reply_waiter({{pid, _} = from, timer, monitor, deadline}, reply) do
    Process.demonitor(monitor, [:flush])
    Process.cancel_timer(timer)

    unless is_integer(deadline) and node(pid) == node() and
             System.monotonic_time(:millisecond) >= deadline do
      GenServer.reply(from, reply)
    end
  end

  defp retain(jobs, finished, capacity) do
    if map_size(jobs) > capacity do
      {{:value, oldest}, finished} = :queue.out(finished)
      {Map.delete(jobs, oldest), finished}
    else
      {jobs, finished}
    end
  end

  defp put_waiters(state, id, []), do: %{state | waiters: Map.delete(state.waiters, id)}
  defp put_waiters(state, id, rest), do: %{state | waiters: Map.put(state.waiters, id, rest)}

  defp fetch(state, id) do
    case Map.fetch(state.jobs, id) do
      {:ok, job} -> {:ok, job}
      :error -> {:error, :not_found}
    end
  end

  # The same closed result contract as a tool (`ExAgent.Tool.result/0`).
  defp normalize({:ok, %ExAgent.Tool.Content{}, _usage}),
    do:
      {:error, interrupted_message("multimodal tool results are unsupported in background jobs")}

  defp normalize({:ok, value, _usage}), do: {:ok, value}
  defp normalize({:tool_error, message, _usage}), do: {:error, error_message(message)}
  defp normalize({:retry, message}), do: {:error, error_message(message)}

  defp normalize({:unknown, reason}) do
    {:error,
     bounded("The effect may have happened. Verify it before retrying. " <> error_text(reason))}
  end

  defp normalize({:unknown, reason, _usage}), do: normalize({:unknown, reason})

  defp normalize({:error, reason}) do
    if ExAgent.RunError.unconfirmed_effect?(reason),
      do: normalize({:unknown, reason}),
      else: {:error, error_message(reason)}
  end

  # A job has no continuation to wait in: the callable ran and its work is elsewhere.
  defp normalize({:defer, _data}), do: {:error, interrupted_message("deferred result")}

  defp normalize({:invalid, :unsupported_return}),
    do: {:error, interrupted_message("unsupported result")}

  defp normalize({:invalid, :unsupported_return, _usage}),
    do: normalize({:invalid, :unsupported_return})

  defp exit_message({%module{__exception__: true}, stacktrace}) when is_list(stacktrace),
    do: interrupted_message("raised " <> Atom.to_string(module))

  defp exit_message(_reason), do: interrupted_message("exit")

  defp interrupted_message(category),
    do:
      "The job did not return a confirmed result (#{category}). Verify its effects before repeating it."

  defp error_message(reason), do: bounded(error_text(reason))

  defp error_text(reason) do
    case safe_reason(reason) do
      text when is_binary(text) -> text
      %{__exception__: true} = exception -> Exception.message(exception)
      projected -> inspect(projected, limit: 20)
    end
  end

  defp safe_reason(%ExAgent.CheckpointError{}), do: "The state checkpoint was not confirmed."

  defp safe_reason(%ExAgent.RunError{reason: reason}) when is_atom(reason), do: reason

  defp safe_reason(%module{} = error) when module in [ExAgent.RunError, ExAgent.RequestError],
    do: ErrorProjection.diagnostic(error)

  defp safe_reason(reason) when is_tuple(reason),
    do: reason |> Tuple.to_list() |> Enum.map(&safe_reason/1) |> List.to_tuple()

  defp safe_reason(%{__exception__: true} = exception), do: exception
  # Maps and lists can hold credentials or private input; job status and
  # notifications reach the model, so only their kind is reported.
  defp safe_reason(reason) when is_map(reason) or is_list(reason), do: :details_withheld
  defp safe_reason(reason), do: reason

  defp bounded(text) do
    text = if String.valid?(text), do: text, else: String.replace_invalid(text, "?")
    shorten(text, 2_048)
  end

  defp detach(text) when is_binary(text) do
    if :binary.referenced_byte_size(text) > byte_size(text), do: :binary.copy(text), else: text
  end

  defp detach(value), do: value

  @doc false
  def result_text(value, max) do
    text =
      cond do
        is_binary(value) and String.valid?(value) ->
          value

        true ->
          case safe_encode(value) do
            {:ok, json} -> json
            _ -> inspect(value, limit: 50, printable_limit: max)
          end
      end

    shorten(text, max)
  end

  defp safe_encode(value) do
    with {:ok, json} <- Jason.encode(value, maps: :strict),
         true <- Tool.JSON.unique_encoded?(json) do
      {:ok, json}
    else
      _ -> :error
    end
  catch
    _, _ -> :error
  end

  defp shorten(text, max) when byte_size(text) <= max, do: text

  defp shorten(text, max),
    do:
      ExAgent.Tool.OutputLimit.shorten(
        text,
        ExAgent.Tool.OutputLimit.new(max_bytes: max(max, 256))
      )
end
