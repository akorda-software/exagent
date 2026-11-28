if Code.ensure_loaded?(Oban) do
  defmodule ExAgent.Jobs.Durable do
    @moduledoc stability: :stable
    @moduledoc """
    PostgreSQL-backed background agents delivered by a host Oban worker.

    **Stability — Stable.**

    For scheduled turns in an existing conversation, see
    `ExAgent.Jobs.Durable.FollowUps`.

    Implement `resolve/2`, or use the `:catalog` option with a
    catalogue or a trusted catalogue builder for its namespace. The
    resolver returns the exact versioned agent, its C7 policy/model references
    and codec, and fresh run options. Each job owns
    its execution scope, expiry and active-time budget. Tools run through the
    agent's normal durable tool path. Delivery supports synchronous Frame3
    execution. Queue arguments contain only a namespace and an opaque job ID.

    Use a dedicated PostgreSQL Repo configuration shared by Oban and C7. Apply
    the unified `ExAgent.Migration` and the Oban migrations in the host.
    Jobs use `exagent_snapshots` for C7 records in the Repo's default schema.
    Set `segments: true` in `use ExAgent.Jobs.Durable` to write fragments.
    Submit or wake inside a host transaction and run
    the worker after commit. Delivery inside a transaction on the worker's Repo
    returns `{:error, {:unsupported, :transactional_delivery}}` before effects.
    Enable Oban Lifeline and implement the optional `recovery/2` callback
    for automatic continuation recovery after a lost delivery. See the
    continuation jobs guide for deployment and the operator inbox.
    """

    alias ExAgent.{Catalog, Continuation, Jobs, Options, Store}

    alias ExAgent.Continuation.{
      Deferral,
      JobAdmission,
      Lease,
      Record,
      Recovery,
      Recovery.Policy,
      Writer
    }

    alias ExAgent.Jobs.Job
    alias ExAgent.Jobs.Durable.{Schema, Storage}
    alias ExAgent.Message.Usage
    alias ExAgent.Message.Part.JobNotice
    alias ExAgent.Retention.Subject
    import Ecto.Query, only: [from: 2]

    @enforce_keys [:namespace, :scope, :worker, :oban, :repo, :prefix]
    defstruct @enforce_keys ++ [segments: false]
    @type t :: %__MODULE__{}
    @type definition_ref :: %{required(String.t()) => String.t()}
    @callback resolve(String.t(), definition_ref()) ::
                {:ok, ExAgent.t(), map(), keyword()} | {:error, term()}

    @doc stability: :candidate
    @doc "Return the trusted catalogue for this namespace, optionally with fresh run options."
    @callback definition(String.t()) :: Catalog.t() | {Catalog.t(), keyword()}

    @doc stability: :candidate
    @doc "Choose a configured Oban queue for a saved definition reference."
    @callback delivery_queue(String.t(), definition_ref()) :: atom() | String.t()

    @doc """
    Look up a stable Server address without activating an owner.
    Return nil to disable notification. If the owner is absent, keep returning
    its address and let the host restore it before waking the same job.
    """
    @callback server(String.t(), String.t()) :: GenServer.server() | nil

    @doc """
    Opt a trusted namespace and versioned definition into automatic recovery.
    The default is manual recovery. Return `:manual` or options with a
    required `:actor` and the regular arity-three continuation `:authorize`
    callback. `:model` is `:cancel` by default, `:leave`, or `:retry` to
    accept possible duplicate provider spend for one linked attempt.

    A delivery consults this side-effect-free callback when a C7 claim has
    expired or its outcome is uncertain. The built-in policy uses the
    matched agent for its declared tool lookup and model
    preflight. Automatic recovery applies to a static Frame3 definition
    with the original references. It allows side-effect-free guardrails
    and pure output validators. Jobs with custom capability hooks, dynamic
    instructions, a progress or approval callback, cost estimator, handoffs,
    delegation, or rehydrated tools use operator recovery.
    """
    @callback recovery(String.t(), definition_ref()) ::
                :manual
                | [
                    actor: term(),
                    authorize: (term(), atom(), map() -> term()),
                    model: :cancel | :leave | :retry
                  ]
    @optional_callbacks server: 2, recovery: 2, resolve: 2, definition: 1, delivery_queue: 2

    @doc """
    Resolve a standalone function tool as a Frame3 agent. The job input is a JSON
    object encoded as text. Two local model steps dispatch once and report the
    confirmed tool status and content as JSON. Permissions, schemas, approvals
    and uncertain effects use the normal durable tool path. Pass trusted run
    options (e.g. `:permissions`) as the last argument.
    """
    @spec tool(definition_ref(), ExAgent.Tool.t(), definition_ref(), keyword()) ::
            {:ok, ExAgent.t(), map(), keyword()}
    def tool(ref, tool, policy, opts \\ []) do
      Options.check!(
        Record.reference?(ref) and Record.reference?(policy),
        "Jobs.Durable.tool",
        :definition,
        "versioned definition and policy references"
      )

      Options.check!(
        match?(%ExAgent.Tool{kind: :function, delegation: nil}, tool),
        "Jobs.Durable.tool",
        :tool,
        "a function tool"
      )

      Options.check!(
        ExAgent.Run.Config.leaf_options?(opts),
        "Jobs.Durable.tool",
        :run_opts,
        "durable agent options"
      )

      model = %ExAgent.Jobs.Durable.ToolModel{name: tool.name}
      agent = ExAgent.new(model: model, tools: [tool])

      {:ok, agent,
       %{
         definition: ref,
         policy: policy,
         model_ref: %{"id" => "exagent-tool-job", "version" => "1"},
         model_codec: ExAgent.Jobs.Durable.ToolModel.codec()
       }, opts}
    end

    @doc """
    Define the host Oban worker. Set `catalog: &catalog/1` for a
    namespace-specific catalogue, or pass a catalogue expression directly.
    The worker evaluates it at delivery. Options besides `:catalog` and
    `:segments` are passed to Oban.
    """
    defmacro __using__(opts) do
      {catalog, opts} = if is_list(opts), do: Keyword.pop(opts, :catalog), else: {nil, opts}

      quote do
        @exagent_store_options ExAgent.Options.validate!(
                                 Keyword.take(unquote(opts), [:segments]),
                                 "Jobs.Durable",
                                 segments: false
                               )

        ExAgent.Options.check!(
          is_boolean(@exagent_store_options[:segments]),
          "Jobs.Durable",
          :segments,
          "a boolean"
        )

        use Oban.Worker, Keyword.delete(unquote(opts), :segments)
        @behaviour ExAgent.Jobs.Durable

        if unquote(not is_nil(catalog)) do
          @impl ExAgent.Jobs.Durable
          def definition(namespace),
            do: ExAgent.Jobs.Durable.definition_for(unquote(catalog), namespace)
        end

        @doc false
        def __exagent_store_segments__, do: @exagent_store_options[:segments]

        @impl Oban.Worker
        def perform(job), do: ExAgent.Jobs.Durable.perform(__MODULE__, job)
      end
    end

    @doc false
    def definition_for(builder, namespace) when is_function(builder, 1), do: builder.(namespace)
    def definition_for(catalog, _namespace), do: catalog

    @new_options [oban: Oban]
    @doc validated_options: {@new_options, []}
    @doc "Bind a worker and an authenticated namespace to a running Oban instance."
    @spec new(module(), String.t(), keyword()) :: t()
    def new(worker, namespace, opts \\ []) do
      opts = Options.validate!(opts, "Jobs.Durable", @new_options)

      bind(worker, namespace, Oban.config(opts[:oban]))
    end

    defp bind(worker, namespace, conf) do
      Options.check!(
        Record.text?(namespace) and not String.contains?(namespace, <<0>>),
        "Jobs.Durable",
        :namespace,
        "a bounded PostgreSQL string"
      )

      Options.check!(
        is_atom(worker) and Code.ensure_loaded?(worker) and
          function_exported?(worker, :new, 2) and
          (function_exported?(worker, :definition, 1) or function_exported?(worker, :resolve, 2)),
        "Jobs.Durable",
        :worker,
        "a durable worker module"
      )

      Options.check!(
        conf.repo.__adapter__() == Ecto.Adapters.Postgres and
          is_nil(conf.get_dynamic_repo) and conf.repo.get_dynamic_repo() == conf.repo,
        "Jobs.Durable",
        :oban,
        "a fixed PostgreSQL Repo"
      )

      {:ok, digest} = Record.digest([Atom.to_string(worker), namespace])

      segments =
        if function_exported?(worker, :__exagent_store_segments__, 0),
          do: worker.__exagent_store_segments__(),
          else: false

      Store.Postgres.validate_config!({conf.repo, segments: segments})

      %__MODULE__{
        worker: worker,
        namespace: namespace,
        oban: conf.name,
        repo: conf.repo,
        prefix: conf.prefix,
        scope: JobAdmission.scope(digest),
        segments: segments
      }
    end

    @doc "Scoped C7 Store on `exagent_snapshots` for authorized decisions and reconciliation."
    @spec store(t()) :: Store.scoped()
    def store(h) do
      config = if h.segments == false, do: h.repo, else: {h.repo, segments: h.segments}
      Store.scoped({Store.Postgres, config}, h.scope)
    end

    @doc deprecated: "Use ExAgent.Migration for new migrations. Removal in 4.0."
    @doc """
    Idempotent SQL for the standalone Jobs schema. Unified migration 1
    installs the same schema. The SQL installs the export
    marker, the durable delivery diagnostic and the index used to find
    reservations by evaluation identity.
    """
    @spec migration_sql() :: String.t()
    defdelegate migration_sql(), to: Storage

    @doc """
    Check the Jobs admission table on the fixed Repo's search path without
    reading job rows. Use `ExAgent.Migration` to install the table and its
    current export marker, delivery diagnostic and index. An incomplete or
    incompatible shape returns `{:error, :jobs_migration_required}`.
    """
    @spec check_schema(module()) ::
            :ok | {:error, :missing_exagent_jobs_table | :jobs_migration_required | :unavailable}
    defdelegate check_schema(repo), to: Storage

    @doc "Mint a job/continuation ID before submitting. Retain this ID across retries."
    @spec new_id(pos_integer()) :: String.t()
    def new_id(ttl_ms \\ 86_400_000) do
      Options.check!(
        is_integer(ttl_ms) and ttl_ms in 1..4_294_967_295,
        "Jobs.Durable",
        :ttl_ms,
        "1 to 4294967295 milliseconds"
      )

      expiry = System.system_time(:millisecond) + ttl_ms
      encode_id(:crypto.strong_rand_bytes(Schema.ordinary_nonce_bytes()), expiry)
    end

    @doc false
    def stable_id(<<nonce::binary-size(16)>>, expiry), do: encode_id(nonce, expiry)

    defp encode_id(nonce, expiry),
      do: "job_" <> Base.url_encode64(<<expiry::64, nonce::binary>>, padding: false)

    @doc """
    Commit admission and its first wake-up in one transaction. The ID embeds its
    immutable expiry. Repeating identical input returns the same ID. A changed
    definition, prompt or budget returns `{:error, :conflict}`. Options are
    `:request_limit` (default 50), `:active_time_limit_ms` (default nil) and
    `:lease_ms` (default 60000). The live worker renews its execution claim
    until completion, approval or the job's deadline or expiry. The job can
    only tighten the agent's limits.
    A committed receipt remains readable during an Oban restart. A new delivery
    requires the handle's configured Repo and prefix or returns `{:error, :unavailable}`.
    A missing Jobs table returns `{:error, :missing_exagent_jobs_table}`.
    An incompatible Jobs schema returns `{:error, :jobs_migration_required}`
    using the same check as `check_schema/1`.
    Apply the unified ExAgent migration on the configured Repo.
    """
    @spec start(t(), String.t(), definition_ref(), String.t(), keyword()) ::
            {:ok, String.t()} | {:error, term()}
    def start(h, id, ref, prompt, opts \\ []), do: start_job(h, id, ref, prompt, opts, :unbounded)

    @doc false
    def start_evaluation(h, nonce, expires, ref, prompt, opts),
      do: start_job(h, stable_id(nonce, expires), ref, prompt, opts, {:evaluation, nonce})

    @doc false
    defdelegate evaluation_reservation(h, nonce), to: Storage

    defp start_job(h, id, ref, prompt, opts, admission) do
      opts =
        Options.validate!(opts, "Jobs.Durable.start",
          request_limit: 50,
          active_time_limit_ms: nil,
          lease_ms: 60_000
        )

      Options.check!(
        Record.reference?(ref),
        "Jobs.Durable.start",
        :definition,
        "a versioned reference"
      )

      Options.check!(
        is_binary(prompt) and byte_size(prompt) <= 1_048_576 and String.valid?(prompt),
        "Jobs.Durable.start",
        :prompt,
        "UTF-8 text up to 1 MiB"
      )

      for k <- [:lease_ms, :request_limit, :active_time_limit_ms],
          k != :active_time_limit_ms or opts[k] != nil do
        Options.check!(
          is_integer(opts[k]) and opts[k] in 1..4_294_967_295,
          "Jobs.Durable.start",
          k,
          "1 to 4294967295 milliseconds"
        )
      end

      spec = %{
        "definition" => ref,
        "prompt" => prompt,
        "active_ms" => opts[:active_time_limit_ms],
        "request_limit" => opts[:request_limit],
        "lease_ms" => opts[:lease_ms]
      }

      with {:ok, expires} <- expiry(id),
           :ok <- check_schema(h.repo),
           :ok <- subject_open(h, id) do
        h.repo.transact(fn -> admit(h, id, spec, expires, admission) end)
      end
    rescue
      DBConnection.ConnectionError -> {:error, {:delivery_unconfirmed, id}}
    end

    defp admit(h, id, spec, expires, {:evaluation, nonce}) do
      with :ok <- Storage.lock_scope(h) do
        case evaluation_reservation(h, nonce) do
          {:error, :not_found} ->
            with {:ok, ^id} <- insert_and_enqueue(h, id, spec, expires, :one_outstanding),
                 do: {:ok, {id, expires}}

          reservation ->
            reservation
        end
      end
    end

    defp admit(h, id, spec, expires, :unbounded),
      do: insert_and_enqueue(h, id, spec, expires, :unbounded)

    defp insert_and_enqueue(h, id, spec, expires, admission) do
      case Storage.insert(h, id, spec, expires) do
        {:ok, :existing} ->
          {:ok, id}

        {:ok, :new} ->
          with :ok <- check_room(h, admission), do: enqueue(h, id, spec["definition"])

        error ->
          error
      end
    end

    defp check_room(_h, :unbounded), do: :ok

    defp check_room(h, :one_outstanding) do
      worker = Oban.Worker.to_string(h.worker)
      active = Enum.map(Oban.Job.unique_states(:incomplete), &Atom.to_string/1)

      query =
        from(job in Oban.Job,
          where:
            job.worker == ^worker and job.state in ^active and
              fragment("?->>'namespace' = ?", job.args, ^h.namespace)
        )

      if h.repo.exists?(query, prefix: h.prefix, log: false, telemetry_event: nil),
        do: {:error, :full},
        else: :ok
    end

    @ordinary_nonce_bytes Schema.ordinary_nonce_bytes()
    defp expiry("job_" <> encoded) when byte_size(encoded) in [32, 36] do
      case Base.url_decode64(encoded, padding: false) do
        {:ok, <<ms::signed-64, nonce::binary>>}
        when ms > 0 and byte_size(nonce) in [16, @ordinary_nonce_bytes] ->
          {:ok, ms}

        _ ->
          {:error, :invalid_record_key}
      end
    end

    defp expiry(_), do: {:error, :invalid_record_key}

    @doc "Return the scoped Server admission key for checking a durable job notification."
    @spec notification_key(t(), String.t()) ::
            {:ok, ExAgent.Server.admission_key()} | {:error, term()}
    def notification_key(h, id) do
      with {:ok, expires} <- expiry(id),
           do: {:ok, ExAgent.Server.Admission.job_key([h.scope, id], expires)}
    end

    @doc "Enqueue a fresh read of an admitted job, e.g. after approval or recovery."
    @spec wake(t(), String.t()) :: {:ok, String.t()} | {:error, term()}
    def wake(h, id) do
      with {:ok, _} <- expiry(id),
           :ok <- Storage.fixed_repo(h),
           :ok <- subject_open(h, id) do
        h.repo.transact(fn ->
          with {:ok, row} <- Storage.read(h, id, :lock),
               {:ok, _} <- Storage.clear_hold(h, row),
               do: enqueue(h, id, row.spec["definition"])
        end)
      end
    end

    defp enqueue(h, id, definition) do
      # Use precisely the configuration checked here. Oban.insert(name, ...)
      # would look up the name again after a possible supervisor replacement.
      with {_, %{repo: repo, prefix: prefix, get_dynamic_repo: nil} = conf}
           when repo == h.repo and prefix == h.prefix <- Oban.Registry.lookup(h.oban) do
        if Oban.Config.get_engine(conf) == Oban.Engines.Inline do
          {:error, {:unsupported, :inline_delivery}}
        else
          opts =
            if function_exported?(h.worker, :delivery_queue, 2),
              do: [unique: false, queue: h.worker.delivery_queue(h.namespace, definition)],
              else: [unique: false]

          changeset = h.worker.new(%{"namespace" => h.namespace, "job_id" => id}, opts)

          case Oban.Engine.insert_job(conf, changeset, []) do
            {:ok, %Oban.Job{conflict?: false}} -> {:ok, id}
            _ -> {:error, :unavailable}
          end
        end
      else
        _ -> {:error, :unavailable}
      end
    end

    @doc """
    Read one `Jobs.Job` snapshot with the confirmed state, bounded result text
    and persisted Server notice receipt in `:notification`.
    A confirmed refusal or delivery diagnostic is reported in `:diagnostic` and `:error`.
    A ready job with a certified quota wait or a pending job with a timer also reports
    `:retry_at` as a UTC `DateTime`.
    Terminal jobs expose qualified usage and the available estimated cost from
    their committed checkpoint.
    Returns `{:error, :unavailable}` if the Repo could not serve the query.
    Returns `{:error, :missing_exagent_snapshots_table}` when the configured Repo
    cannot find the C7 table. Apply the unified ExAgent migration on that Repo.
    Both worker configurations read supported inline and fragmented formats.
    """
    @spec status(t(), String.t()) :: {:ok, Job.t()} | {:error, term()}
    def status(h, id) do
      with {:ok, _} <- expiry(id),
           {:ok, row} <- read_status_row(h, id),
           {:ok, status, run} <- inspect_run(h, row) do
        record = run && run.record

        {diagnostic, error} =
          case JobAdmission.diagnostics(record, status) do
            {nil, nil} ->
              delivery_diagnostics(row, run, status) || lease_diagnostics(record, status)

            diagnostics ->
              diagnostics
          end

        job =
          %Job{
            backend: :durable,
            id: id,
            name: row.spec["definition"]["id"],
            status: status,
            result: get_in(record, ["execution", "progress", "job_result"]),
            error: error,
            diagnostic: diagnostic,
            retry_at: retry_at(row, record, status),
            notification: row.notice
          }

        {:ok, terminal_accounting(job, record)}
      end
    end

    defp terminal_accounting(%{status: status} = job, %{"snapshot" => %{"usage" => data}})
         when status in [:succeeded, :failed, :denied, :expired, :cancelled] do
      usage = data |> Usage.from_map!() |> Usage.for_export()
      Job.with_accounting(job, usage)
    end

    defp terminal_accounting(job, _record), do: job

    defp lease_diagnostics(%{"execution" => %{"state" => "claimed"} = e}, :recovery_required) do
      reason =
        if Lease.deadline_reached?(e, e["lease_until"]),
          do: :deadline_exceeded,
          else: :continuation_lease_expired

      {ExAgent.ErrorProjection.diagnostic(reason), Atom.to_string(reason)}
    end

    defp lease_diagnostics(_, _), do: {nil, nil}

    defp delivery_diagnostics(row, run, status)
         when status in [:queued, :ready, :approved, :blocked, :recovery_required] do
      revision = (run && run.revision) || 0

      case Jason.decode(row.delivery_diagnostic || "") do
        {:ok, [^revision, type, nil]} when is_binary(type) ->
          {%{type: type}, type}

        {:ok, [^revision, "definition_incompatible" = type, field]} when is_binary(field) ->
          {%{type: type, field: field}, type}

        _ ->
          nil
      end
    end

    defp delivery_diagnostics(_, _, _), do: nil

    defp retry_at(_, record, :ready), do: retry_datetime(JobAdmission.retry_at(record))

    defp retry_at(row, %{"execution" => execution}, :pending) do
      case Deferral.next_timer(execution) do
        {at, _, _} -> retry_datetime(min(at, expires_at(row, execution)))
        nil -> nil
      end
    end

    defp retry_at(_, _, _), do: nil

    defp retry_datetime(at) when is_integer(at) do
      case DateTime.from_unix(at, :millisecond) do
        {:ok, time} -> time
        _ -> nil
      end
    end

    defp retry_datetime(_), do: nil

    defp read_status_row(h, id) do
      case Store.protect(fn -> Storage.read(h, id) end, :load) do
        {:error, {kind, _}} when kind in [:exception, :exit, :throw] -> {:error, :unavailable}
        reply -> reply
      end
    end

    @doc false
    def claim_result_export(h, id) do
      if h.repo.in_transaction?() do
        {:error, {:unsupported, :transactional_delivery}}
      else
        # Only the collector that receives the committed claim may export.
        # Keep the claim if the callback dies or confirmation is lost.
        case Storage.mark_result_export(h, id, nil, "sending") do
          {:ok, 1} -> {:ok, :claimed}
          {:ok, 0} -> {:ok, :already_claimed}
          {:error, _} = error -> error
        end
      end
    end

    @doc false
    def confirm_result_export(h, id) do
      case Storage.mark_result_export(h, id, "sending", "dispatched") do
        {:ok, 1} -> :ok
        _ -> {:error, :delivery_unconfirmed}
      end
    end

    @doc """
    Poll committed state until completion, an operator boundary or the wait deadline in milliseconds.
    Returns the same job snapshot as `status/2`. Waiting never affects notice delivery.
    The budget covers the connection pool, receipt and continuation reads. At the deadline,
    return the last confirmed state, or `{:error, :timeout}` if no read completed in time.
    Supply a positive budget in `1..4_294_962_295` milliseconds.
    Use `status/2` to perform one read.
    """
    @spec wait(t(), String.t(), pos_integer()) :: {:ok, Job.t()} | {:error, term()}
    def wait(h, id, ms) do
      Jobs.validate_wait!(ms)
      deadline = System.monotonic_time(:millisecond) + ms

      with {:ok, _} <- expiry(id), :ok <- Storage.fixed_repo(h) do
        poll(h, id, deadline, {:error, :timeout})
      end
    end

    defp poll(h, id, deadline, last) do
      remaining = deadline - System.monotonic_time(:millisecond)

      if remaining > 0 do
        # One checkout deadline covers both the receipt and C7 query. The owner
        # also bounds time in the pool queue, before a connection is checked out.
        reader = Task.async(fn -> read_committed(h, id, deadline) end)
        reply = Task.yield(reader, max(deadline - System.monotonic_time(:millisecond), 0))
        if is_nil(reply), do: Task.shutdown(reader, :brutal_kill)
        remaining = deadline - System.monotonic_time(:millisecond)

        case reply do
          {:ok, {:ok, %{status: status}} = result}
          when remaining > 0 and status in [:queued, :starting, :running, :ready, :approved] ->
            Process.sleep(min(remaining, 200))
            poll(h, id, deadline, result)

          {:ok, result} when remaining > 0 ->
            result

          _ ->
            last
        end
      else
        last
      end
    end

    defp read_committed(h, id, deadline) do
      h.repo.checkout(fn -> status(h, id) end, deadline: deadline)
    rescue
      _ -> {:error, :unavailable}
    catch
      :exit, _ -> {:error, :unavailable}
    end

    @doc """
    Build tenant-scoped `job_status` and `wait_job` tools. `:max_wait_seconds`
    caps one model wait (default 60). Both tools observe the committed state.
    They use the JSON projection of `ExAgent.Jobs.tools/2`.
    """
    @spec tools(t(), keyword()) :: [ExAgent.Tool.t()]
    def tools(h, opts \\ []),
      do: Jobs.query_tools(&status(h, &1), &wait(h, &1, &2), opts)

    defp inspect_run(h, row) do
      case Continuation.get(store(h), row.id, diagnostics: true) do
        {:ok, %{status: status, record: record} = run} ->
          e = record["execution"]

          if e["request_id"] == row.token and e["definition"] == row.spec["definition"] do
            status = public_status(status, row, e)
            held? = status in [:ready, :approved] and row.held_revision == record["revision"]
            {:ok, if(held?, do: :blocked, else: status), run}
          else
            {:error, :record_mismatch}
          end

        {:error, :not_found} ->
          {:ok, absent_status(row), nil}

        {:error, %{__struct__: Postgrex.Error, postgres: %{code: :undefined_table}}} ->
          {:error, :missing_exagent_snapshots_table}

        {:error, {:unsupported_store_format, _, _, _}} = error ->
          error

        {:error, _} ->
          {:error, :unavailable}
      end
    end

    defp absent_status(%{phase: "queued", expires: expires, now: now}) when expires <= now,
      do: :expired

    defp absent_status(%{phase: "queued", held_revision: 0}), do: :blocked
    defp absent_status(%{phase: "queued"}), do: :queued
    defp absent_status(%{phase: "expired"}), do: :expired
    defp absent_status(%{phase: "retired"}), do: :cancelled

    defp absent_status(%{phase: "started", starting_until: until, now: now}) when until > now,
      do: :starting

    defp absent_status(_), do: :recovery_required

    defp public_status(
           :completed,
           _,
           %{"model_ref" => %{"id" => "exagent-tool-job", "version" => "1"}} = execution
         ) do
      case Jason.decode(execution["progress"]["job_result"] || "") do
        {:ok, %{"status" => "succeeded"}} -> :succeeded
        _ -> :failed
      end
    end

    defp public_status(:completed, _, _), do: :succeeded
    defp public_status(:uncertain, _, _), do: :recovery_required

    defp public_status(s, row, e) when s in [:claimed, :executing] do
      if e["lease_until"] <= row.now, do: :recovery_required, else: :running
    end

    defp public_status(s, row, execution) when s in [:pending, :approved, :ready] do
      cond do
        expires_at(row, execution) <= row.now ->
          :expiry_due

        s != :pending and get_in(execution, ~w(progress active_budget remaining_ms)) == 0 ->
          :recovery_required

        true ->
          s
      end
    end

    defp public_status(s, _, _), do: s

    defp expires_at(row, execution) do
      min(
        row.expires,
        min(execution["expires_at"] || row.expires, execution["deadline_at"] || row.expires)
      )
    end

    @doc false
    def perform(worker, %Oban.Job{conf: conf, args: %{"namespace" => namespace, "job_id" => id}}) do
      h = bind(worker, namespace, conf)

      with {:ok, _} <- expiry(id),
           false <- h.repo.in_transaction?(),
           :ok <- subject_open(h, id),
           {:ok, row} <- Storage.read(h, id),
           {:ok, status, run} <- inspect_run(h, row) do
        deliver(h, row, status, run)
      else
        true ->
          {:error, {:unsupported, :transactional_delivery}}

        {:error, reason}
        when reason in [:not_found, :invalid_record_key, :record_mismatch, :subject_erased] ->
          {:cancel, reason}

        error ->
          error
      end
    rescue
      # Oban retains worker errors. Host callbacks can raise with private input.
      _ -> {:error, :delivery_failed}
    catch
      _, _ -> {:error, :delivery_failed}
    end

    defp subject_open(h, id) do
      case Subject.open?(store(h), id) do
        # Admission can queue work before the C7 table exists. Delivery uses
        # inspect_run/2 for the actionable missing-table error in that case.
        {:error, %{__struct__: Postgrex.Error, postgres: %{code: :undefined_table}}} -> :ok
        reply -> reply
      end
    end

    defp deliver(
           _h,
           row,
           :ready,
           %{record: %{"execution" => %{"progress" => %{"job_refusal" => %{"retry_at" => at}}}}}
         )
         when is_integer(at) and at > row.now,
         do: snooze_until(row.now, at)

    defp deliver(h, row, status, run) when status in [:queued, :ready, :approved] do
      with {:ok, agent, opts, _tools} <- resolve(h, row, run) do
        case status do
          :queued ->
            case Storage.start(h, row, row.spec["lease_ms"]) do
              {:ok, 1} ->
                config = Map.put(opts[:continuation], :snapshot_fence, :absent)

                result =
                  ExAgent.run_internal(
                    agent,
                    row.spec["prompt"],
                    Keyword.put(opts, :continuation, config)
                  )

                after_attempt(h, row, result, :start)

              {:ok, 0} ->
                {:snooze, 1}

              error ->
                error
            end

          _ ->
            result =
              ExAgent.resume_internal(agent, run.continuation, opts)

            after_attempt(h, row, result, {:resume, run.revision})
        end
      else
        {:error, {:definition_unavailable, _} = reason} ->
          snooze_definition(h, row, run, reason)

        {:error, reason} ->
          hold(h, row, run, reason)
      end
    end

    defp deliver(_h, _row, :starting, _), do: {:snooze, 5}

    defp deliver(_h, _row, :running, %{record: record}) do
      if JobAdmission.confirmed_hold?(record), do: :ok, else: {:snooze, 5}
    end

    defp deliver(h, row, :recovery_required, %{status: status} = run)
         when status in [:claimed, :executing, :uncertain] do
      if function_exported?(h.worker, :recovery, 2) do
        case h.worker.recovery(h.namespace, row.spec["definition"]) do
          :manual -> :ok
          opts -> recover_delivery(h, row, run, opts)
        end
      else
        :ok
      end
    end

    defp deliver(_h, _row, status, _) when status in [:recovery_required, :blocked], do: :ok

    defp deliver(h, row, :pending, %{record: %{"execution" => execution}} = run) do
      expiry = expires_at(row, execution)

      case Deferral.next_timer(execution) do
        {at, _, _} when at <= row.now ->
          runtime = %{
            store: store(h),
            actor: :clock,
            authorize: &authorize_timer/3,
            policy: Policy.default(),
            on_ready: nil
          }

          recovery_delivery(Recovery.advance(run, row.now, runtime))

        {at, _, _} ->
          snooze_until(row.now, min(at, expiry))

        nil ->
          snooze_until(row.now, expiry)
      end
    end

    defp deliver(h, row, :expiry_due, %{record: record}) do
      case Continuation.decide(store(h), row.id, :expire,
             record_id: record["record_id"],
             revision: record["revision"],
             operation_id: "job-expire-" <> row.token,
             actor: :clock,
             authorize: fn :clock, :expire, _ -> {:ok, "exagent-job-expiry"} end
           ) do
        {:ok, _} -> {:snooze, 1}
        {:error, _} -> {:error, :expiry_unconfirmed}
      end
    end

    defp deliver(h, row, status, _record), do: notify(h, row, status)

    defp authorize_timer(:clock, operation, _) when operation in [:wake_timer, :expire],
      do: {:ok, "exagent-job-timer"}

    defp snooze_until(now, at),
      do: {:snooze, min(86_400, max(1, div(at - now + 999, 1_000)))}

    defp recover_delivery(h, row, run, opts) do
      label = "Jobs.Durable.recovery"

      opts =
        Options.validate!(opts, label, [:actor, :authorize, model: :cancel], [:actor, :authorize])

      Options.check!(
        is_function(opts[:authorize], 3),
        label,
        :authorize,
        "an arity-three function"
      )

      Options.check!(
        opts[:model] in [:cancel, :leave, :retry],
        label,
        :model,
        ":cancel, :leave or :retry"
      )

      # A quota hold may follow unjournaled preparation or require a host repair.
      # Leave it in place even when the recovered definition would be safe.
      with false <- JobAdmission.confirmed_hold?(run.record),
           {:ok, agent, run_opts, tools} <- resolve(h, row, run),
           true <- replay_safe?(agent, run_opts, run.record) do
        binding = run_opts[:continuation]

        model =
          if opts[:model] == :retry,
            do: {:retry, fn _effect -> {:ok, agent, binding} end},
            else: opts[:model]

        scope = h.scope

        policy =
          Policy.default(
            model: model,
            resolve_tool: fn %{namespace: ^scope, effect: %{tool_name: name}} ->
              tools[name]
            end
          )

        runtime = %{
          store: store(h),
          actor: opts[:actor],
          authorize: opts[:authorize],
          policy: policy
        }

        recovery_delivery(Recovery.advance(run, row.now, runtime))
      else
        {:error, {:definition_unavailable, _} = reason} ->
          snooze_definition(h, row, run, reason)

        {:error, {:definition_incompatible, _} = reason} ->
          hold(h, row, run, reason)

        _ ->
          Recovery.leave()
          :ok
      end
    end

    defp replay_safe?(agent, opts, %{"execution" => execution}) do
      config = opts[:continuation]
      frame = get_in(execution, ~w(progress runtime))

      match?(%{"frame_version" => 3, "children" => children} when children == %{}, frame) and
        not Map.has_key?(frame, "handoff") and
        Enum.all?(
          [:definition, :policy, :model_ref],
          &(config[&1] === execution[Atom.to_string(&1)])
        ) and
        Enum.all?([:on_progress, :approve, :estimate_cost], &is_nil(opts[&1])) and
        is_nil(config[:rehydrate_tools]) and agent.handoffs == [] and
        Enum.all?(agent.instructions, &match?(%ExAgent.Message.Part.System{}, &1)) and
        Enum.all?(agent.capabilities, &is_struct(&1, ExAgent.Guardrail)) and
        Enum.all?(agent.output_validators, &match?({:pure, _}, &1)) and
        Enum.all?(agent.tools, &is_nil(&1.delegation))
    end

    # Keep the same persisted delivery live across the recovery CAS and its
    # subsequent resume or notice. Lifeline can rescue a loss before the snooze
    # is acknowledged. A redelivery reads the current journal again.
    defp recovery_delivery(result) when result in [:applied, :replayed, :skip], do: {:snooze, 1}
    defp recovery_delivery({:rejected, :recover, :invalid_transition}), do: {:snooze, 1}
    defp recovery_delivery({:rejected, _, :conflict}), do: {:snooze, 1}

    defp recovery_delivery({:rejected, :wake_timer, reason})
         when reason in [:operation_conflict, :timer_not_due, :clock_regressed],
         do: {:snooze, 1}

    defp recovery_delivery({:rejected, _, reason})
         when reason in [:unavailable, :invalid_store_return] or
                is_struct(reason, Postgrex.Error) or
                is_struct(reason, DBConnection.ConnectionError),
         do: {:error, :unavailable}

    defp recovery_delivery({:rejected, _, {kind, _}}) when kind in [:exception, :exit, :throw],
      do: {:error, :unavailable}

    defp recovery_delivery(_), do: :ok

    defp resolve(h, row, run) do
      ref = row.spec["definition"]
      identity = if run, do: Catalog.record_identity(run.record), else: ref

      with {:ok, %ExAgent{} = agent, %{definition: ^ref} = binding, opts, tools} <-
             worker_definition(h, ref, identity),
           true <-
             Enum.all?(
               Map.keys(binding),
               &(&1 in [
                   :definition,
                   :policy,
                   :model_ref,
                   :model_codec,
                   :rehydrate_tools,
                   :max_checkpoint_bytes
                 ])
             ),
           true <- ExAgent.Run.Config.leaf_options?(opts),
           :ok <- ExAgent.Continuation.Delegation.check_agent(agent, :agent),
           {:ok, config} <-
             Writer.config(
               Map.merge(binding, %{
                 id: row.id,
                 store: store(h),
                 request_id: row.token,
                 durability: :durable,
                 lease_ms: row.spec["lease_ms"],
                 active_time_limit_ms: row.spec["active_ms"],
                 expires_at: row.expires,
                 job_result: true
               })
             ) do
        opts = ExAgent.Run.Config.run_options!(Keyword.put(opts, :continuation, config))
        agent = ExAgent.Run.Config.definition!(agent)
        limits = agent.usage_limits || %ExAgent.UsageLimits{}
        limit = min(limits.request_limit || row.spec["request_limit"], row.spec["request_limit"])

        {:ok, %{agent | usage_limits: %{limits | request_limit: limit}},
         Keyword.put(opts, :runtime_namespace, h.namespace), tools}
      else
        {:error, {code, _}} = error
        when code in [:definition_unavailable, :definition_incompatible] ->
          error

        _ ->
          {:error, :invalid_continuation_configuration}
      end
    rescue
      ArgumentError -> {:error, :invalid_continuation_configuration}
    end

    defp worker_definition(%{worker: worker, namespace: namespace}, ref, identity) do
      if function_exported?(worker, :definition, 1) do
        {catalog, opts} =
          case worker.definition(namespace) do
            {catalog, opts} -> {catalog, opts}
            catalog -> {catalog, []}
          end

        case Catalog.cast(catalog) do
          {:ok, catalog} -> resolve_catalog(catalog, ref, identity, opts)
          :error -> {:error, :invalid_continuation_configuration}
        end
      else
        case worker.resolve(namespace, ref) do
          {:ok, %ExAgent{} = agent, binding, opts} ->
            {:ok, agent, binding, opts, Map.new(agent.tools, &{&1.name, &1})}

          {:error, :not_found} ->
            {:error, {:definition_unavailable, ref}}

          result ->
            result
        end
      end
    end

    defp resolve_catalog(catalog, ref, identity, opts) when is_list(opts) do
      case Catalog.resolve(catalog, ref) do
        {:ok, %{kind: :agent} = entry} ->
          binding = ExAgent.Testing.bind_policy(entry.binding, opts[:fixture])

          with {:ok, _} <- Catalog.check_identity(%{entry | binding: binding}, identity),
               do: {:ok, entry.agent, entry.binding, opts, entry.tools}

        {:ok, _} ->
          {:error, {:definition_incompatible, :kind}}

        {:error, _} = error ->
          error
      end
    end

    defp resolve_catalog(_, _, _, _), do: {:error, :invalid_continuation_configuration}

    # Always re-read after runtime errors, including an ACK lost after a terminal CAS.
    defp after_attempt(h, row, result, mode) do
      with {:ok, row} <- Storage.read(h, row.id), {:ok, status, run} <- inspect_run(h, row) do
        record = run && run.record
        retry_at = JobAdmission.retry_at(record)

        cond do
          is_nil(record) and mode == :start ->
            after_unrecorded_start(h, row, result)

          status == :ready and is_integer(retry_at) and mode != {:resume, record["revision"]} ->
            snooze_until(row.now, retry_at)

          status in [:ready, :approved] and
              match?({:error, %ExAgent.RunError{reason: :continuation_conflict}}, result) ->
            {:snooze, 1}

          status in [:ready, :approved] and match?({:error, _}, result) ->
            {:error, reason} = result
            hold(h, row, run, reason)

          status in [:ready, :approved] ->
            {:snooze, 1}

          true ->
            deliver(h, row, status, run)
        end
      end
    end

    defp after_unrecorded_start(
           h,
           row,
           {:error, %ExAgent.RunError{reason: {:continuation_checkpoint_failed, :expired}}}
         ) do
      with {:ok, 1} <- Storage.expire_start(h, row), do: notify(h, row, :expired)
    end

    defp after_unrecorded_start(h, row, result) do
      reason =
        case result do
          {:error, reason} -> reason
          _ -> :host_recovery_required
        end

      with {:ok, _} <- Storage.block(h, row, diagnostic(0, reason)),
           do: {:cancel, :host_recovery_required}
    end

    defp hold(h, row, run, reason) do
      revision = (run && run.revision) || 0
      with {:ok, _} <- Storage.hold(h, row, revision, diagnostic(revision, reason)), do: :ok
    end

    defp snooze_definition(h, row, run, reason) do
      revision = (run && run.revision) || 0

      with {:ok, _} <- Storage.note_delivery(h, row, diagnostic(revision, reason)),
           do: {:snooze, 15}
    end

    defp diagnostic(revision, %ExAgent.RunError{reason: reason}), do: diagnostic(revision, reason)

    defp diagnostic(revision, reason) do
      reason =
        if field = Catalog.binding_field(reason),
          do: {:definition_incompatible, field},
          else: reason

      diag = ExAgent.ErrorProjection.diagnostic(reason)
      Jason.encode!([revision, diag.type, diag[:field]])
    end

    defp notify(h, %{notice: "pending"} = row, status) do
      server =
        if function_exported?(h.worker, :server, 2), do: h.worker.server(h.namespace, row.id)

      if is_nil(server) do
        with {:ok, _} <- Storage.notice(h, row, "pending", "disabled"), do: :ok
      else
        case Storage.notice(h, row, "pending", "sending") do
          {:ok, 1} ->
            notice = %JobNotice{
              job_id: row.id,
              tool_name: row.spec["definition"]["id"],
              status: status
            }

            {:ok, key} = notification_key(h, row.id)

            case Jobs.deliver_notice(server, notice, key) do
              :ok ->
                with {:ok, _} <- Storage.notice(h, row, "sending", "admitted"), do: :ok

              {:error, :subject_erased} ->
                with {:ok, _} <- Storage.notice(h, row, "sending", "abandoned"), do: :ok

              {:error, {:delivery_unconfirmed, _}} ->
                with {:ok, _} <- Storage.notice(h, row, "sending", "unconfirmed"), do: :ok

              {:error, reason}
              when reason in [:result_unconfirmed, :idempotency_expired, :idempotency_conflict] ->
                with {:ok, _} <- Storage.notice(h, row, "sending", "unconfirmed"), do: :ok

              {:error, reason} ->
                with {:ok, _} <- Storage.notice(h, row, "sending", "pending"),
                     do: {:error, reason}
            end

          {:ok, 0} ->
            :ok

          error ->
            error
        end
      end
    end

    defp notify(_, _, _), do: :ok

    @doc """
    Record the host's verified notice outcome after the old sender has stopped.
    `:admitted` records receipt. `:abandon` retires the notice without sending.
    Authorize the operator and verify Server history first.
    """
    @spec reconcile_notice(t(), String.t(), :admitted | :abandon) :: :ok | {:error, term()}
    def reconcile_notice(h, id, outcome) when outcome in [:admitted, :abandon] do
      with {:ok, row} <- Storage.read(h, id),
           true <- row.notice in ["sending", "unconfirmed"],
           target = if(outcome == :admitted, do: "admitted", else: "abandoned"),
           {:ok, 1} <- Storage.notice(h, row, row.notice, target) do
        :ok
      else
        {:error, _} = error -> error
        _ -> {:error, :conflict}
      end
    end

    @doc """
    Retire a lost initial admission with no C7 record after its lease. Authorize
    the operator, stop the original worker and verify external effects first.
    The original job can never start again. Wake it to deliver its terminal notice.
    """
    @spec retire_start(t(), String.t()) :: :ok | {:error, term()}
    def retire_start(h, id) do
      with {:ok, row} <- Storage.read(h, id),
           {:ok, :recovery_required, nil} <- inspect_run(h, row),
           {:ok, 1} <- Storage.retire_start(h, row) do
        :ok
      else
        {:error, _} = error -> error
        _ -> {:error, :conflict}
      end
    end

    @doc """
    Erase one expired admission after the execution has settled. The compact
    tombstone protects against clock rollback and stale submissions. The
    installed PostgreSQL maintenance can fold tombstones of ordinary IDs into
    a durable expiry watermark. C7 history follows its own pruning policy.
    An outstanding notice or uncertain effect preserves the receipt.
    """
    @spec prune(t(), String.t()) :: {:ok, non_neg_integer()} | {:error, term()}
    def prune(h, id) do
      with {:ok, _} <- expiry(id),
           {:ok, row} <- Storage.read(h, id),
           {:ok, status, _} <- inspect_run(h, row) do
        if status in [:expired, :succeeded, :failed, :denied, :cancelled] and
             row.notice in ["disabled", "admitted", "abandoned"] and row.expires <= row.now,
           do: Storage.prune_expired(h, row),
           else: {:error, :active_or_retained}
      end
    end

    @doc false
    def erase_evaluation(h, nonce) do
      with :ok <- Storage.fixed_repo(h),
           :ok <- check_schema(h.repo),
           {:ok, ids} <- Storage.evaluation_ids(h, nonce) do
        {batch, rest} = Enum.split(ids, 100)
        complete = if rest == [], do: :deleted, else: {:retained, :evaluation_batch_remaining}

        Enum.reduce(batch, complete, fn id, previous ->
          case erase_job(h, id) do
            :deleted -> previous
            other -> other
          end
        end)
      end
    end

    @doc false
    def erase_job(h, id) do
      store = store(h)

      with {:ok, expires} <- expiry(id),
           :ok <- Storage.fixed_repo(h),
           :ok <- check_schema(h.repo),
           {:ok, %{phase: phase, fence: fence}} when phase in [:closing, :sealed] <-
             Subject.access(store, id, :fence),
           {:ok, %{outcome: outcome}} <- Subject.access(store, id, {:erase, fence, false}) do
        case outcome do
          :deleted -> Storage.erase_admission(h, id, expires)
          {:retained, _} = retained -> retained
        end
      end
    end
  end
end
