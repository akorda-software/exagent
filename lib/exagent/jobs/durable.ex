if Code.ensure_loaded?(Oban) do
  defmodule ExAgent.Jobs.Durable do
    @moduledoc """
    PostgreSQL-backed background agents delivered by a host Oban worker.

    Implement `resolve/2` on a module using this module. Return the exact
    versioned agent, its C7 policy/model references and codec, and fresh run
    options. The resolver is a trusted, side-effect-free lookup. Each job owns
    its execution scope, expiry and active-time budget. Tools run through the
    agent's normal durable tool path. Delivery supports synchronous Frame3
    execution. Queue arguments contain only a namespace and an opaque job ID.

    Use a dedicated PostgreSQL Repo configuration shared by Oban and C7. Apply
    `migration_sql/0`, the Oban migrations and the Store.Postgres migrations in
    a host release migration. See the continuation jobs guide for recovery.
    """

    alias ExAgent.{Continuation, Jobs, Options, Store}
    alias ExAgent.Continuation.{Record, Writer}
    alias ExAgent.Jobs.Durable.Storage
    alias ExAgent.Jobs.Job

    @enforce_keys [:namespace, :scope, :worker, :oban, :repo]
    defstruct @enforce_keys
    @type t :: %__MODULE__{}
    @type definition_ref :: %{required(String.t()) => String.t()}
    @callback resolve(String.t(), definition_ref()) ::
                {:ok, ExAgent.t(), map(), keyword()} | {:error, term()}
    @callback server(String.t(), String.t()) :: GenServer.server() | nil
    @optional_callbacks server: 2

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

    @doc "Define the host Oban worker. Options are passed to Oban.Worker."
    defmacro __using__(opts) do
      quote do
        use Oban.Worker, unquote(opts)
        @behaviour ExAgent.Jobs.Durable
        @impl Oban.Worker
        def perform(job), do: ExAgent.Jobs.Durable.perform(__MODULE__, job)
      end
    end

    @doc "Bind a worker and an authenticated namespace to a running Oban instance."
    @spec new(module(), String.t(), keyword()) :: t()
    def new(worker, namespace, opts \\ []) do
      opts = Options.validate!(opts, "Jobs.Durable", oban: Oban)

      Options.check!(
        Record.text?(namespace) and not String.contains?(namespace, <<0>>),
        "Jobs.Durable",
        :namespace,
        "a bounded PostgreSQL string"
      )

      Options.check!(
        is_atom(worker) and Code.ensure_loaded?(worker) and
          function_exported?(worker, :resolve, 2) and function_exported?(worker, :new, 1),
        "Jobs.Durable",
        :worker,
        "a durable worker module"
      )

      conf = Oban.config(opts[:oban])

      Options.check!(
        conf.repo.__adapter__() == Ecto.Adapters.Postgres and
          is_nil(conf.get_dynamic_repo) and conf.repo.get_dynamic_repo() == conf.repo,
        "Jobs.Durable",
        :oban,
        "a fixed PostgreSQL Repo"
      )

      {:ok, digest} = Record.digest([Atom.to_string(worker), namespace])

      %__MODULE__{
        worker: worker,
        namespace: namespace,
        oban: opts[:oban],
        repo: conf.repo,
        scope: "exagent-jobs-" <> digest
      }
    end

    @doc "Scoped C7 Store for the host's authorized decisions and reconciliation."
    @spec store(t()) :: Store.scoped()
    def store(h), do: Store.scoped({Store.Postgres, h.repo}, h.scope)

    @doc "Idempotent SQL for the host's admission table."
    @spec migration_sql() :: String.t()
    defdelegate migration_sql(), to: Storage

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

      "job_" <>
        Base.url_encode64(<<expiry::64, :crypto.strong_rand_bytes(16)::binary>>, padding: false)
    end

    @doc """
    Commit admission and its first wake-up in one transaction. The ID embeds its
    immutable expiry. Repeating identical input returns the same ID. A changed
    definition, prompt or budget returns `{:error, :conflict}`. Options are
    `:request_limit` (default 50), `:active_time_limit_ms` (default nil) and
    `:lease_ms` (default 60000). The job can only tighten the agent's limits.
    """
    @spec start(t(), String.t(), definition_ref(), String.t(), keyword()) ::
            {:ok, String.t()} | {:error, term()}
    def start(h, id, ref, prompt, opts \\ []) do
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

      with {:ok, expires} <- expiry(id), :ok <- queue_available(h) do
        h.repo.transact(fn ->
          case Storage.insert(h, id, spec, expires) do
            {:ok, :existing} -> {:ok, id}
            {:ok, :new} -> enqueue(h, id)
            error -> error
          end
        end)
      end
    rescue
      DBConnection.ConnectionError -> {:error, {:delivery_unconfirmed, id}}
    end

    defp expiry("job_" <> encoded) when byte_size(encoded) == 32 do
      case Base.url_decode64(encoded, padding: false) do
        {:ok, <<ms::signed-64, _::128>>} when ms > 0 -> {:ok, ms}
        _ -> {:error, :invalid_record_key}
      end
    end

    defp expiry(_), do: {:error, :invalid_record_key}

    # Inline execution inside the admission transaction cannot see the committed
    # row from the independent C7 writer process. Exercise delivery with manual queues.
    defp queue_available(h) do
      if Oban.Config.get_engine(Oban.config(h.oban)) == Oban.Engines.Inline,
        do: {:error, {:unsupported, :inline_delivery}},
        else: :ok
    end

    @doc "Enqueue a fresh read of an admitted job, e.g. after approval or recovery."
    @spec wake(t(), String.t()) :: {:ok, String.t()} | {:error, term()}
    def wake(h, id) do
      with {:ok, _} <- expiry(id),
           {:ok, row} <- Storage.read(h, id),
           :ok <- queue_available(h) do
        h.repo.transact(fn ->
          with {:ok, _} <- Storage.clear_hold(h, row), do: enqueue(h, id)
        end)
      end
    end

    defp enqueue(h, id) do
      changeset = h.worker.new(%{"namespace" => h.namespace, "job_id" => id})

      case Oban.insert(h.oban, changeset) do
        {:ok, _} -> {:ok, id}
        {:error, _} -> {:error, :unavailable}
      end
    end

    @doc "Read the authoritative state, bounded result text and Server notice receipt."
    @spec job_status(t(), String.t()) :: {:ok, map()} | {:error, term()}
    def job_status(h, id) do
      with {:ok, _} <- expiry(id),
           {:ok, row} <- Storage.read(h, id),
           {:ok, status, record} <- inspect_run(h, row) do
        {:ok,
         %{
           id: id,
           name: row.spec["definition"]["id"],
           status: status,
           result: get_in(record, ["execution", "progress", "job_result"]),
           notification: row.notice
         }}
      end
    end

    @doc "Poll until completion, an operator boundary or the monotonic wait deadline (milliseconds)."
    @spec wait_job(t(), String.t(), non_neg_integer()) :: {:ok, map()} | {:error, term()}
    def wait_job(h, id, ms) do
      Options.check!(
        is_integer(ms) and ms in 0..4_294_962_295,
        "Jobs.Durable.wait_job",
        :timeout,
        "0 to 4294962295 milliseconds"
      )

      poll(h, id, System.monotonic_time(:millisecond) + ms)
    end

    defp poll(h, id, deadline) do
      result = job_status(h, id)
      remaining = deadline - System.monotonic_time(:millisecond)

      if match?(
           {:ok, %{status: s}} when s in [:queued, :starting, :running, :ready, :approved],
           result
         ) and remaining > 0 do
        Process.sleep(min(remaining, 200))
        poll(h, id, deadline)
      else
        result
      end
    end

    @doc "Build tenant-scoped job_status and wait_job tools. :max_wait is in seconds."
    @spec tools(t(), keyword()) :: [ExAgent.Tool.t()]
    def tools(h, opts \\ []),
      do: Jobs.query_tools(&report(job_status(h, &1)), &report(wait_job(h, &1, &2)), opts)

    defp report({:ok, job}),
      do: %{
        "job_id" => job.id,
        "status" => Atom.to_string(job.status),
        "name" => job.name,
        "result" => job.result,
        "notification" => job.notification
      }

    defp report({:error, reason}) when is_atom(reason), do: %{"error" => Atom.to_string(reason)}

    defp inspect_run(h, row) do
      case Continuation.get(store(h), row.id) do
        {:ok, %{status: status, record: record}} ->
          e = record["execution"]

          if e["request_id"] == row.token and e["definition"] == row.spec["definition"] do
            status = public_status(status, row, e)
            held? = status in [:ready, :approved] and row.held_revision == record["revision"]
            {:ok, if(held?, do: :blocked, else: status), record}
          else
            {:error, :record_mismatch}
          end

        {:error, :not_found} ->
          {:ok, absent_status(row), nil}

        {:error, _} ->
          {:error, :unavailable}
      end
    end

    defp absent_status(%{phase: "queued", expires: expires, now: now}) when expires <= now,
      do: :expired

    defp absent_status(%{phase: "queued", held_revision: 0}), do: :blocked
    defp absent_status(%{phase: "queued"}), do: :queued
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

    defp public_status(s, row, _)
         when s in [:pending, :approved, :ready] and row.expires <= row.now, do: :expiry_due

    defp public_status(s, _, %{"progress" => %{"active_budget" => %{"remaining_ms" => 0}}})
         when s in [:ready, :approved], do: :recovery_required

    defp public_status(s, _, _), do: s

    @doc false
    def perform(worker, %Oban.Job{conf: conf, args: %{"namespace" => namespace, "job_id" => id}}) do
      h = new(worker, namespace, oban: conf.name)

      with {:ok, _} <- expiry(id),
           {:ok, row} <- Storage.read(h, id),
           {:ok, status, record} <- inspect_run(h, row) do
        deliver(h, row, status, record)
      else
        {:error, reason} when reason in [:not_found, :invalid_record_key, :record_mismatch] ->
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

    defp deliver(h, row, status, record) when status in [:queued, :ready, :approved] do
      with {:ok, agent, opts} <- resolve(h, row) do
        case status do
          :queued ->
            case Storage.start(h, row, row.spec["lease_ms"]) do
              {:ok, 1} ->
                config = Map.put(opts[:continuation], :snapshot_fence, :absent)

                result =
                  ExAgent.run(agent, row.spec["prompt"], Keyword.put(opts, :continuation, config))

                after_attempt(h, row, result, :start)

              {:ok, 0} ->
                {:snooze, 1}

              error ->
                error
            end

          _ ->
            result = ExAgent.resume(agent, Record.runtime_reference(record, row.id), opts)
            after_attempt(h, row, result, :resume)
        end
      else
        {:error, :invalid_continuation_configuration} -> hold(h, row, record)
      end
    end

    defp deliver(_h, _row, status, _) when status in [:starting, :running], do: {:snooze, 5}
    defp deliver(_h, _row, status, _) when status in [:recovery_required, :blocked], do: :ok

    defp deliver(_h, row, :pending, _),
      do: {:snooze, min(86_400, max(1, div(row.expires - row.now + 999, 1000)))}

    defp deliver(h, row, :expiry_due, record) do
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

    defp deliver(h, row, status, record), do: notify(h, row, status, record)

    defp resolve(h, row) do
      ref = row.spec["definition"]

      with {:ok, %ExAgent{} = agent, %{definition: ^ref} = binding, opts} <-
             h.worker.resolve(h.namespace, ref),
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
        limits = agent.usage_limits || %ExAgent.UsageLimits{}
        limit = min(limits.request_limit || row.spec["request_limit"], row.spec["request_limit"])

        {:ok, %{agent | usage_limits: %{limits | request_limit: limit}},
         Keyword.put(opts, :continuation, config)}
      else
        _ -> {:error, :invalid_continuation_configuration}
      end
    end

    # Always re-read after runtime errors, including an ACK lost after a terminal CAS.
    defp after_attempt(h, row, result, mode) do
      with {:ok, row} <- Storage.read(h, row.id), {:ok, status, record} <- inspect_run(h, row) do
        cond do
          is_nil(record) and mode == :start ->
            with {:ok, _} <- Storage.block(h, row), do: {:cancel, :host_recovery_required}

          status in [:ready, :approved] and
              match?({:error, %ExAgent.RunError{reason: :continuation_conflict}}, result) ->
            {:snooze, 1}

          status in [:ready, :approved] and match?({:error, _}, result) ->
            hold(h, row, record)

          status in [:ready, :approved] ->
            {:snooze, 1}

          true ->
            deliver(h, row, status, record)
        end
      end
    end

    defp hold(h, row, record) do
      with {:ok, _} <- Storage.hold(h, row, (record && record["revision"]) || 0), do: :ok
    end

    defp notify(h, %{notice: "pending"} = row, status, record) do
      server =
        if function_exported?(h.worker, :server, 2), do: h.worker.server(h.namespace, row.id)

      if is_nil(server) do
        with {:ok, _} <- Storage.notice(h, row, "pending", "disabled"), do: :ok
      else
        case Storage.notice(h, row, "pending", "sending") do
          {:ok, 1} ->
            job = %Job{
              id: row.id,
              name: row.spec["definition"]["id"],
              status: notice_status(status),
              result: get_in(record, ["execution", "progress", "job_result"]),
              error: if(status != :succeeded, do: Atom.to_string(status))
            }

            case Jobs.notify_server(server, job) do
              :ok ->
                with {:ok, _} <- Storage.notice(h, row, "sending", "admitted"), do: :ok

              {:error, reason} when reason in [:queue_full, :unavailable] ->
                with {:ok, _} <- Storage.notice(h, row, "sending", "pending"),
                     do: {:error, reason}

              {:error, _} ->
                with {:ok, _} <- Storage.notice(h, row, "sending", "unconfirmed"), do: :ok
            end

          {:ok, 0} ->
            :ok

          error ->
            error
        end
      end
    end

    defp notify(_, _, _, _), do: :ok
    defp notice_status(:expired), do: :timeout
    defp notice_status(s) when s in [:succeeded, :cancelled], do: s
    defp notice_status(_), do: :failed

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
    Remove one expired admission after the execution has settled. C7 history
    follows its own pruning policy. An outstanding notice or uncertain effect
    preserves the receipt. A stale wake-up cannot recreate an admission.
    """
    @spec prune(t(), String.t()) :: {:ok, non_neg_integer()} | {:error, term()}
    def prune(h, id) do
      with {:ok, _} <- expiry(id),
           {:ok, row} <- Storage.read(h, id),
           {:ok, status, _} <- inspect_run(h, row) do
        if status in [:expired, :succeeded, :failed, :denied, :cancelled] and
             row.notice in ["disabled", "admitted", "abandoned"] and row.expires <= row.now,
           do: Storage.delete_expired(h, row),
           else: {:error, :active_or_retained}
      end
    end
  end
end
