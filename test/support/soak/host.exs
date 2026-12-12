defmodule Soak.Effect do
  @moduledoc false

  def write(key, reference) do
    release(ledger(:write, [reference, key, self()]), reference)
    {:ok, reference}
  end

  def response(reference, key, evidence) do
    release(ledger(:response, [reference, key, evidence, self()]), reference)
  end

  defp release(result, reference) do
    case result do
      :written ->
        :ok

      :parked ->
        receive do
          {:release_after_write, ^reference} -> :ok
        after
          45_000 -> exit(:soak_effect_gate_timed_out)
        end
    end
  end

  def lookup(key), do: ledger(:lookup, [key])

  defp ledger(operation, args) do
    controller = Application.fetch_env!(:chat_host, :soak_controller)
    :erpc.call(controller, Soak.Ledger, operation, args, 5_000)
  end
end

defmodule Soak.Model do
  @moduledoc false
  alias ExAgent.Models.Test
  alias ExAgent.Message.Part.User

  # Test scripts run in the dispatch process. Correlate with the public
  # attempt event without passing the run's private scope to the adapter.
  def attach do
    {:ok, _} = Application.ensure_all_started(:telemetry)

    :telemetry.attach(
      __MODULE__,
      [:exagent, :model, :attempt, :start],
      &__MODULE__.track_attempt/4,
      nil
    )
  end

  def track_attempt(_, _, %{source: :test, run_id: run_id, model_request_id: call_id}, _) do
    Process.put(__MODULE__, {run_id, call_id})
    :ok
  end

  def track_attempt(_, _, _, _), do: :ok

  def track(%ExAgent{model: model} = agent), do: %{agent | model: track(model)}

  def track(%Test{} = model) do
    script =
      Enum.with_index(model.script, fn _, index ->
        fn messages, params ->
          {run_id, call_id} = Process.delete(__MODULE__)
          {:ok, response, next} = Test.request(%{model | index: index}, messages, nil, params)

          reference =
            Enum.find_value(List.last(messages).parts, fn
              %User{content: "review " <> reference} -> reference
              %User{content: content} -> content
              _ -> nil
            end)

          evidence = %{response: response, model_data: %{"index" => next.index}}
          :ok = Soak.Effect.response(reference, {run_id, call_id}, evidence)
          response
        end
      end)

    %{model | script: script}
  end
end

defmodule Soak.Chat do
  @moduledoc false
  alias ChatHost.Agents.Chat, as: Generated
  alias ExAgent.{Catalog, Coordination, Models.Test, Tool}
  alias ExAgent.Message.Part.{ToolCall, User}

  @codec %{dump: &__MODULE__.dump_model/1, load: &__MODULE__.load_model/2}
  @child %{
    definition: %{"id" => "soak-child", "version" => "1"},
    policy: %{"id" => "soak-child-policy", "version" => "1"},
    model_ref: %{"id" => "soak-child-model", "version" => "1"},
    model_codec: @codec
  }

  defdelegate namespace(scope), to: Generated
  defdelegate authorize(scope, operation, target), to: Generated

  def continuation(namespace, root) do
    %{Generated.continuation(namespace, root) | lease_ms: 12_000}
  end

  def agent(_namespace) do
    delegate = Coordination.delegation_tool(child(), name: "child_review", continuation: @child)
    ExAgent.new(model: model(&root_response/2), tools: [delegate, tool()])
  end

  def tool do
    Tool.new(
      name: "publish",
      description: "Record one synthetic effect after review",
      parameters_json_schema: %{
        "type" => "object",
        "properties" => %{"reference" => %{"type" => "string"}},
        "required" => ["reference"],
        "additionalProperties" => false
      },
      effect: :write,
      requires_approval: true,
      timeout: 50_000,
      call: &write/2,
      reconcile: &Soak.Effect.lookup/1
    )
  end

  defp write(ctx, %{"reference" => reference}),
    do: Soak.Effect.write(ctx.idempotency_key, reference)

  def catalog(namespace, root) do
    binding =
      Map.take(continuation(namespace, root), [:definition, :policy, :model_ref, :model_codec])

    Catalog.new([{binding.definition, root, binding}, {@child.definition, child(), @child}])
  end

  defp child, do: ExAgent.new(model: model(&child_response/2), tools: [tool()])
  defp model(first), do: Soak.Model.track(%Test{script: [first, "Turn finished."]})

  defp root_response(messages, _opts) do
    case prompt(messages) do
      "chat " <> _ -> "Chat finished."
      "review " <> reference -> calls("publish", %{"reference" => reference})
      "child " <> reference -> calls("child_review", %{"prompt" => reference})
    end
  end

  defp child_response(messages, _opts), do: calls("publish", %{"reference" => prompt(messages)})

  defp prompt(messages) do
    %User{content: content} = Enum.find(List.last(messages).parts, &is_struct(&1, User))
    content
  end

  defp calls(tool, args),
    do: {:tool_calls, [%ToolCall{tool_name: tool, tool_call_id: tool, args: args}]}

  def dump_model(%Test{index: index}), do: {:ok, %{"index" => index}}
  def load_model(%Test{} = model, %{"index" => index}), do: {:ok, %{model | index: index}}
end

defmodule Soak.Host do
  @moduledoc false
  import Ecto.Query, only: [from: 2]
  alias ChatHost.{Agents, Chat, Repo}
  alias ChatHost.Accounts.{Scope, User}
  alias ChatHost.Agents.{Approvals, Billing.Refunds.Worker, ResumeWorker}
  alias ExAgent.{Continuation, Conversations, Jobs.Durable, Retention, Server}

  @requester %Scope{user: %User{id: 1}}
  @reviewer %Scope{user: %User{id: 2}}
  @namespace "user/1"
  @manager Agents.Conversations
  @timeout 4_000
  @tombstone_ttl 45_000

  def dispatch(operation, args) do
    apply(__MODULE__, operation, args)
  rescue
    DBConnection.ConnectionError -> {:error, :database_unavailable}
  end

  def boot(config, controller) do
    Application.put_all_env(config, persistent: true)
    Application.put_env(:req_llm, :load_dotenv, false, persistent: true)
    Application.put_env(:chat_host, :soak_controller, controller, persistent: true)
    Application.put_env(:chat_host, :exagent_chat, Soak.Chat, persistent: true)
    Application.put_env(:chat_host, :exagent_recovery_interval_ms, 2_000, persistent: true)

    Application.put_env(
      :chat_host,
      :exagent_review_namespaces,
      %{"user/2" => [@namespace, {Worker, @namespace}]},
      persistent: true
    )

    repo =
      :chat_host
      |> Application.fetch_env!(Repo)
      |> Keyword.merge(
        pool: DBConnection.ConnectionPool,
        pool_size: 5,
        timeout: @timeout,
        log: false
      )

    Application.put_env(:chat_host, Repo, repo, persistent: true)

    oban =
      :chat_host
      |> Application.fetch_env!(Oban)
      |> Keyword.merge(
        testing: :disabled,
        queues: [exagent: 3],
        lifeline: [interval: {5, :seconds}, rescue_after: {30, :seconds}],
        pruner: [interval: {10, :seconds}, max_age: {60, :seconds}]
      )

    Application.put_env(:chat_host, Oban, oban, persistent: true)
    :ok = Soak.Model.attach()
    {:ok, _apps} = Application.ensure_all_started(:chat_host)

    # A replacement VM may be sampled before its first turn. Load the
    # framework and generated consumer before exposing the peer so that
    # the memory trend measures work against the same code baseline.
    for app <- [:exagent, :chat_host] do
      :ok = :code.ensure_modules_loaded(Application.spec(app, :modules))
    end

    :ok
  end

  def open(:job), do: Durable.new_id(180_000)
  def open(_kind), do: Chat.create(@requester).id

  def submit(:job, id, reference, _admission_key) do
    Worker.start(jobs(), id, reference, lease_ms: 12_000)
  end

  def submit(kind, id, reference, admission_key) do
    Conversations.call(@manager, key(id), fn server ->
      Server.send_message(server, "#{kind} #{reference}",
        idempotency_key: admission_key,
        stream_text: true,
        timeout: @timeout
      )
    end)
  end

  def review(kind, id, decision) do
    with {:ok, [%Continuation.ApprovalRequest{} = request]} <-
           Continuation.pending(store(kind), id) do
      case {kind, request.delegation_path} do
        {:child, [%{tool_name: "child_review"}]} -> :ok
        {other, []} when other != :child -> :ok
        invalid -> raise "Unexpected approval path #{inspect(invalid)}"
      end

      Approvals.resolve(@reviewer, request, %{"action" => to_string(decision)})
    end
  end

  def observe(kind, id) do
    with {:ok, run} <- Continuation.get(store(kind), id) do
      status = if kind == :job, do: Durable.status(jobs(), id), else: nil
      {:ok, Map.put(run, :job_status, status)}
    end
  end

  def owner(id), do: Conversations.whereis(@manager, key(id))

  def reconcile_model(kind, id, run, effect, evidence) do
    catalog =
      if kind == :job do
        {_definition, catalog} = Worker.catalog_lock()
        catalog
      else
        Soak.Chat.catalog(@namespace, Soak.Chat.agent(@namespace))
      end

    opts = [
      record_id: run.record_id,
      revision: run.revision,
      operation_id: "soak-model/" <> effect.effect_id,
      actor: {id, run.record_id, effect.run_id, effect.call_id},
      authorize: &authorize_model/3,
      catalog: catalog
    ]

    with {:ok, reply} <-
           Continuation.reconcile_model(store(kind), id, effect.effect_id, evidence, opts) do
      wake(kind, id, run, reply)
    end
  end

  defp authorize_model({id, record_id, run_id, call_id}, :reconcile_model, %{
         id: id,
         record_id: record_id,
         run_id: run_id,
         call_id: call_id
       }),
       do: {:ok, "soak-model-ledger"}

  defp authorize_model(_, _, _), do: {:error, :unauthorized}

  def reconcile(kind, id, run, effect) do
    opts = [
      record_id: run.record_id,
      revision: run.revision,
      operation_id: "soak-reconcile/" <> effect.effect_id,
      actor: :system,
      authorize: &Agents.authorize/3,
      tool: Soak.Chat.tool()
    ]

    with {:ok, reply} <- Continuation.reconcile_tool(store(kind), id, effect.effect_id, opts) do
      wake(kind, id, run, reply)
    end
  end

  defp wake(:job, id, _, _) do
    with {:ok, ^id} <- Durable.wake(jobs(), id), do: :ok
  end

  defp wake(_, _, run, reply) do
    ResumeWorker.wake_recovered(%{
      namespace: @namespace,
      kind: :agent,
      continuation: reply.continuation,
      definition: run.definition
    })
  end

  def erase(kind, id) do
    opts =
      if kind == :job do
        [jobs: [{{Durable, jobs()}, id}]]
      else
        [owners: List.wrap(owner(id))]
      end

    with {:ok, receipt} <-
           Retention.erase(store(kind), id, [{:tombstone_ttl, @tombstone_ttl} | opts]),
         {:journal, :deleted} <- {:journal, receipt[:journal]},
         :sealed <- receipt[:tombstone],
         true <- Enum.all?(receipt[:jobs], &(&1 == :deleted)) do
      if kind != :job do
        Repo.delete_all(
          from(row in Chat.Conversation, where: row.id == ^id and row.owner_id == @namespace)
        )
      end

      :ok
    end
  end

  def memory do
    %{
      memory_bytes: Map.new(:erlang.memory()),
      process_count: :erlang.system_info(:process_count),
      schedulers: :erlang.system_info(:schedulers_online),
      ets_tables: length(:ets.all()),
      os_pid: System.pid()
    }
  end

  def sql do
    %{rows: tables} =
      Repo.query!("""
      SELECT relname, quote_ident(relname), pg_total_relation_size(c.oid)
      FROM pg_class c JOIN pg_namespace n ON c.relnamespace = n.oid
      WHERE n.nspname = 'public' AND c.relkind = 'r'
      ORDER BY relname
      """)

    tables =
      Map.new(tables, fn [name, quoted, bytes] ->
        %{rows: [[rows]]} = Repo.query!("SELECT count(*) FROM public.#{quoted}")
        {name, %{rows: rows, bytes: bytes}}
      end)

    %{rows: [[markers, expired_markers]]} =
      Repo.query!("""
      SELECT count(*) FILTER (WHERE key LIKE 'retention_subject:%'),
             count(*) FILTER (WHERE data LIKE 'sealed_until:%' AND
               CASE WHEN data LIKE 'sealed_until:%' THEN split_part(data, ':', 3)::bigint END
                 <= floor(extract(epoch FROM clock_timestamp()) * 1000))
      FROM exagent_snapshots
      """)

    %{rows: [[pruned_jobs]]} =
      Repo.query!("SELECT count(*) FROM exagent_jobs WHERE phase = 'pruned'")

    %{
      tables: tables,
      markers: markers,
      expired_markers: expired_markers,
      pruned_jobs: pruned_jobs
    }
  end

  defp jobs, do: Durable.new(Worker, @namespace)
  defp store(:job), do: Durable.store(jobs())
  defp store(_kind), do: Agents.store(@namespace)
  defp key(id), do: {@namespace, id}
end
