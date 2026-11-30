defmodule ExAgent.Dashboard.Data do
  @moduledoc false
  # What the page reads and how it shows it. Every read goes through the
  # public runtime queries or scoped Store inventories.

  alias ExAgent.{Continuation, Runtime, Store}
  alias ExAgent.Dashboard.{Inspection, InspectorActions}
  alias ExAgent.Message.Usage
  alias ExAgent.UsageLimits.Budget

  @list_limit 10_000
  @usage_limit 500
  @refresh_timeout 1_000
  @info_timeout 500
  @event_page 256
  @event_reads 8
  @kept_events 50
  @statuses [
    :pending,
    :uncertain,
    :ready,
    :approved,
    :claimed,
    :executing,
    :completed,
    :failed,
    :denied,
    :expired,
    :cancelled
  ]

  ## Options

  def session!([]), do: %{config: nil}

  def session!(config: name) when is_atom(name) and not is_nil(name), do: %{config: name}
  def session!(_), do: invalid!(:options, "[] or [config: :server_configuration_name]")

  def config!(%{config: nil}), do: config_options!([])

  def config!(%{config: name}) do
    pages = Application.get_env(:exagent_dashboard, :pages, [])

    with true <- Keyword.keyword?(pages),
         {:ok, opts} <- Keyword.fetch(pages, name) do
      config_options!(opts)
    else
      _ -> invalid!(:config, "a name from the server's :exagent_dashboard, :pages configuration")
    end
  end

  defp config_options!(opts) do
    unless Keyword.keyword?(opts), do: invalid!(:config, "a keyword list")

    opts =
      Keyword.validate!(opts,
        content: false,
        conversations: nil,
        continuations: nil,
        inspector: false,
        inspector_actions: nil,
        spend_budget: nil
      )

    config = %{
      content: content!(opts[:content]),
      conversations: listing!(opts[:conversations], :conversations),
      continuations: listing!(opts[:continuations], :continuations),
      inspector: opts[:inspector],
      inspector_actions: InspectorActions.config!(opts[:inspector_actions]),
      spend_budget: budget_accessor!(opts[:spend_budget])
    }

    unless is_boolean(config.inspector), do: invalid!(:inspector, "a boolean")

    if config.inspector and is_nil(config.conversations) and is_nil(config.continuations),
      do: invalid!(:inspector, "configured with :conversations or :continuations")

    if config.inspector_actions && !config.inspector,
      do: invalid!(:inspector_actions, "configured with inspector: true")

    config
  end

  defp content!(false), do: false

  defp content!({:redact, {m, f, a}} = content) when is_atom(m) and is_atom(f) and is_list(a),
    do: content

  defp content!(_) do
    invalid!(
      :content,
      "false or {:redact, {module, function, args}}; a function is not accepted " <>
        "because it is not stable across nodes or code versions"
    )
  end

  defp listing!(nil, _key), do: nil

  defp listing!(opts, key) do
    unless Keyword.keyword?(opts), do: invalid!(key, "a keyword list")
    opts = Keyword.validate!(opts, [:scope, :namespaces, limit: 50])

    unless opts[:limit] in 1..100,
      do: invalid!(key, "a :limit in 1..100")

    %{
      scope: mfa!(opts[:scope], key),
      namespaces: mfa!(opts[:namespaces], key),
      limit: opts[:limit]
    }
  end

  defp mfa!({m, f, a} = mfa, _key) when is_atom(m) and is_atom(f) and is_list(a), do: mfa

  defp mfa!(_, :spend_budget),
    do: invalid!(:spend_budget, "a {module, function, args} returning a Budget")

  defp mfa!(_, key), do: invalid!(key, ":scope and :namespaces as {m, f, args}")

  defp budget_accessor!(nil), do: nil
  defp budget_accessor!(mfa), do: mfa!(mfa, :spend_budget)

  defp invalid!(key, expected) do
    raise ArgumentError, "ExAgent.Dashboard #{inspect(key)} must be #{expected}"
  end

  def statuses, do: @statuses

  def deadline, do: System.monotonic_time(:millisecond) + @refresh_timeout

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp list(opts, deadline) do
    case remaining(deadline) do
      0 -> {:error, :unavailable}
      timeout -> Runtime.list([{:timeout, timeout} | opts])
    end
  end

  defp read_before(deadline, read, fallback) do
    if remaining(deadline) == 0 do
      fallback
    else
      task = Task.async(read)

      case Task.yield(task, remaining(deadline)) do
        {:ok, result} ->
          if remaining(deadline) > 0, do: result, else: fallback

        _ ->
          Task.shutdown(task, :brutal_kill)
          fallback
      end
    end
  end

  ## Process tables

  # One table page: entries of `kind` on `node`, searched and sorted by their
  # index fields, then a content-free summary of each displayed row.
  def rows(kind, params, node, deadline \\ deadline()) do
    %{search: search, sort_by: sort_by, sort_dir: dir, limit: limit} = params

    case list([kind: kind, node: node, limit: @list_limit], deadline) do
      {:ok, entries} ->
        matched = Enum.filter(entries, &matches?(&1, search))

        page =
          matched
          |> Enum.sort_by(&Map.get(&1, sort_by), dir)
          |> Enum.take(limit)
          |> summaries(deadline, &table_summary/2)
          |> Enum.map(&row(kind, &1))

        total =
          if length(entries) == @list_limit,
            do: "#{length(matched)}+",
            else: length(matched)

        {page, total}

      {:error, :unavailable} ->
        {[], "unavailable"}
    end
  end

  defp matches?(_entry, nil), do: true

  defp matches?(entry, search),
    do:
      String.contains?(show(entry.id), search) or String.contains?(show(entry.namespace), search)

  # Every task receives the remaining time of the same refresh. Consume
  # replies as they arrive so one stalled owner cannot hide healthy peers.
  defp summaries(entries, deadline, read) do
    results =
      entries
      |> Task.async_stream(fn entry -> {entry.pid, read.(entry.pid, deadline)} end,
        max_concurrency: 32,
        ordered: false,
        timeout: remaining(deadline),
        on_timeout: :kill_task
      )
      |> Enum.reduce_while(%{}, fn reply, results ->
        case {reply, remaining(deadline)} do
          {_, 0} -> {:halt, results}
          {{:ok, {pid, info}}, _} -> {:cont, Map.put(results, pid, info)}
          _ -> {:cont, results}
        end
      end)

    Enum.map(entries, fn entry -> {entry, Map.get(results, entry.pid, {:error, :timeout})} end)
  end

  defp summary(pid, deadline) do
    case min(@info_timeout, remaining(deadline)) do
      0 -> {:error, :timeout}
      timeout -> Runtime.info(pid, timeout: timeout)
    end
  end

  defp table_summary(pid, deadline) do
    with {:error, reason} <- summary(pid, deadline) do
      {:error, reason, vm_stats(pid, deadline)}
    end
  end

  defp vm_stats(pid, deadline) do
    with timeout when timeout > 0 <- min(@info_timeout, remaining(deadline)),
         stats when is_list(stats) <-
           :erpc.call(
             node(pid),
             :erlang,
             :process_info,
             [pid, [:memory, :message_queue_len]],
             timeout
           ) do
      Map.new(stats)
    else
      _ -> %{}
    end
  catch
    _, _ -> %{}
  end

  defp row(kind, {entry, info}) do
    base = %{
      entry: encode(entry.pid),
      id: show(entry.id),
      namespace: show(entry.namespace),
      started_at: time(entry.started_at)
    }

    Map.merge(base, columns(kind, info))
  end

  defp columns(:server, {:ok, info}) do
    %{
      status: show(info.status),
      queue: info.pending.count,
      run: (info.current && show(info.current.run_id)) || "",
      tokens: measure(tokens(info.usage)),
      cache_hit_ratio: cache_hit_ratio(info.usage),
      cost: cost(info.usage),
      history: info.history.count,
      memory: bytes(info.process.memory),
      mailbox: info.process.message_queue_len
    }
  end

  defp columns(:session, {:ok, info}) do
    %{
      status: show(info.status),
      participants: info.participants,
      current: participant(info.current),
      revision: show(info.revision),
      memory: bytes(info.process.memory),
      mailbox: info.process.message_queue_len
    }
  end

  defp columns(:jobs, {:ok, info}) do
    %{
      status: "#{info.running}/#{info.max_running} running",
      finished: info.finished,
      memory: bytes(info.process.memory),
      mailbox: info.process.message_queue_len
    }
  end

  # A process that does not answer in time: its mailbox comes from the VM,
  # which does not wait in that queue.
  defp columns(kind, {:error, reason}), do: columns(kind, {:error, reason, %{}})

  defp columns(kind, {:error, reason, stats}) do
    extra = if kind == :server, do: %{cache_hit_ratio: "unknown"}, else: %{}

    %{
      status: if(reason == :timeout, do: "no reply", else: show(reason)),
      memory: bytes(stats[:memory]),
      mailbox: show(stats[:message_queue_len])
    }
    |> Map.merge(extra)
  end

  ## Detail

  def encode(pid) when is_pid(pid), do: List.to_string(:erlang.pid_to_list(pid))

  # Only a pid of the selected node; Runtime answers :unavailable for any
  # process that is not an indexed Server, Session or Jobs.
  def decode(entry, node) when is_binary(entry) and byte_size(entry) <= 64 do
    pid = :erlang.list_to_pid(String.to_charlist(entry))
    if node(pid) == node, do: {:ok, pid}, else: :error
  rescue
    ArgumentError -> :error
  end

  def decode(_entry, _node), do: :error

  def detail(entry, node, deadline \\ deadline()) do
    detail = %{
      entry: entry,
      node: node,
      pid: nil,
      info: nil,
      error: nil,
      events: [],
      cursor: nil,
      lost: false,
      pending: nil
    }

    case decode(entry, node) do
      {:ok, pid} -> read(%{detail | pid: pid}, deadline)
      :error -> %{detail | error: "Not an ExAgent process on this node."}
    end
  end

  def read(detail, deadline \\ deadline())
  def read(%{pid: nil} = detail, _deadline), do: detail
  def read(detail, deadline), do: read_events(detail, @event_reads, deadline)

  # Runtime applies the typed, content-free projection on the owner's node.
  # Both paging and recovery from an expired cursor share one read budget.
  defp read_events(detail, 0, _deadline), do: detail

  defp read_events(detail, reads, deadline) do
    reply =
      case min(@info_timeout, remaining(deadline)) do
        0 ->
          {:error, :timeout}

        timeout ->
          Runtime.info(detail.pid, events: @event_page, after: detail.cursor, timeout: timeout)
      end

    case reply do
      {:ok, %{events: %{items: items, cursor: next}} = info} ->
        events = Enum.take(detail.events ++ items, -@kept_events)

        detail = %{
          detail
          | info: Map.delete(info, :events),
            events: events,
            cursor: next,
            error: nil
        }

        if length(items) == @event_page,
          do: read_events(detail, reads - 1, deadline),
          else: detail

      {:ok, info} ->
        %{detail | info: info, events: [], cursor: nil, error: nil}

      {:error, {:cursor_expired, _head}} ->
        read_events(%{detail | cursor: nil, events: [], lost: true}, reads - 1, deadline)

      {:error, reason} ->
        %{detail | info: nil, pending: nil, error: process_error(reason)}
    end
  end

  def pending(%{pid: pid}, content) when is_pid(pid) do
    case Runtime.pending(pid, content: content) do
      {:ok, items} -> {:ok, items}
      {:error, reason} -> {:error, process_error(reason)}
    end
  end

  defp process_error(:unavailable), do: "The process is unavailable."
  defp process_error(:timeout), do: "No reply within the timeout."
  defp process_error(:result_unconfirmed), do: "The result is unconfirmed."
  defp process_error(_), do: "Could not read the process state."

  def fields(%{kind: :server} = info) do
    [
      {"Status", show(info.status)},
      {"Agent", show(info.agent_id)},
      {"Namespace", show(info.namespace)},
      {"Emitter", show(info.emitter_id)},
      {"Current run", show(info.current)},
      {"Queue", "#{info.pending.count} (#{bytes(info.pending.bytes)})"},
      {"History",
       "#{info.history.count} messages (#{bytes(info.history.bytes)}), " <>
         "last #{show(info.history.last_role)}"},
      {"Tokens", usage_line(info.usage)},
      {"Cache hit ratio", cache_hit_ratio(info.usage)},
      {"Cost", cost(info.usage)},
      {"Persistence", persistence(info.persistence)},
      {"Continuation", show(info.continuation)},
      {"Idle", if(is_integer(info.idle_ms), do: "#{info.idle_ms} ms", else: "—")},
      {"Attachments", show(info.attachments)}
      | process_fields(info.process)
    ]
  end

  def fields(%{kind: :session} = info) do
    [
      {"Status", show(info.status)},
      {"Session", show(info.session_id)},
      {"Namespace", show(info.namespace)},
      {"Current participant", participant(info.current)},
      {"Participants", show(info.participants)},
      {"Revision", show(info.revision)},
      {"Shared state", bytes(info.shared_state.bytes)}
      | process_fields(info.process)
    ]
  end

  def fields(%{kind: :jobs} = info) do
    [
      {"Running", "#{info.running} of #{info.max_running}"},
      {"Finished", show(info.finished)}
      | process_fields(info.process)
    ]
  end

  def fields(_info), do: []

  def job_rows(%{jobs: jobs}) do
    for job <- jobs do
      %{
        id: show(job.id),
        name: show(job.name),
        status: show(job.status),
        started_at: time(job.started_at)
      }
    end
  end

  def job_rows(_info), do: []

  defp process_fields(process) do
    [
      {"Memory", bytes(process.memory)},
      {"Mailbox", show(process.message_queue_len)},
      {"Reductions", show(process.reductions)}
    ]
  end

  def event_row(event) do
    %{
      seq: event.seq,
      type: show(event.type),
      run_id: show(event.run_id),
      request_id: show(event.request_id),
      occurred_at: time(event.occurred_at),
      payload: short(event_payload(event.payload))
    }
  end

  defp event_payload(%{pending: pending} = payload) when is_list(pending),
    do: %{payload | pending: Enum.map(pending, &event_payload/1)}

  defp event_payload(%{delegation_path: path} = payload) when is_list(path) do
    safe_path = Enum.map(path, &Map.take(&1, [:parent_run_id, :run_id, :tool_name, :call_ref]))
    %{payload | delegation_path: safe_path}
  end

  defp event_payload(payload), do: payload

  ## Scoped Store inventories

  defp namespaces(%{namespaces: {m, f, a}}) do
    case apply(m, f, a) do
      list when is_list(list) -> {:ok, Enum.map(list, &to_string/1)}
      _ -> {:error, "Could not read the configured namespaces."}
    end
  catch
    _, _ -> {:error, "Could not read the configured namespaces."}
  end

  # Authorize the selection on every read. A cursor is usable only with the
  # same resolved Store and namespace; both are server-side state.
  def inventory(kind, config, requested, status, cursor, deadline) do
    empty = %{namespace: nil, namespaces: [], after: nil, rows: [], next: nil, error: nil}

    read = fn ->
      case namespaces(config) do
        {:ok, namespaces} ->
          namespace = if requested == :first, do: List.first(namespaces), else: requested
          page = %{empty | namespaces: namespaces}

          if namespace in namespaces do
            inventory_scope(kind, config, %{page | namespace: namespace}, status, cursor)
          else
            page
          end

        {:error, message} ->
          %{empty | error: message}
      end
    end

    read_before(deadline, read, %{empty | error: "The Store page did not answer in time."})
  end

  defp inventory_scope(kind, %{limit: limit} = config, page, status, cursor) do
    namespace = page.namespace

    with {:ok, scope} <- resolve_scope(config, namespace),
         after_key = cursor_for(scope, cursor),
         {:ok, rows, next} <- inventory_page(kind, scope, limit, status, after_key) do
      %{page | after: bind_cursor(scope, after_key), rows: rows, next: bind_cursor(scope, next)}
    else
      {:error, reason} -> %{page | error: store_error(reason)}
    end
  catch
    _, _ -> %{page | error: "Could not read the selected Store page."}
  end

  defp cursor_for(scope, {scope, key}), do: key
  defp cursor_for(_, _), do: nil

  defp bind_cursor(_scope, nil), do: nil
  defp bind_cursor(scope, key), do: {scope, key}

  defp resolve_scope(%{scope: {m, f, a}}, namespace) do
    scope = apply(m, f, [namespace | a])

    # Store.scoped/2 preserves an existing scope for this namespace.
    case Store.scoped(scope, namespace) do
      ^scope when not is_nil(scope) -> {:ok, scope}
      _ -> {:error, :scope_mismatch}
    end
  rescue
    _ in [ArgumentError, FunctionClauseError] -> {:error, :scope_mismatch}
  end

  defp inventory_page(:conversations, scope, limit, _status, cursor) do
    with {:ok, %{items: headers, cursor: next}} <-
           Store.list_agent_headers(scope, limit: limit, after: cursor) do
      rows =
        for header <- headers do
          %{id: header.agent_id, revision: header.revision, updated_at: time(header.updated_at)}
        end

      {:ok, rows, next}
    end
  end

  defp inventory_page(:continuations, scope, limit, status, cursor) do
    opts = [limit: limit, after: cursor] ++ if(status, do: [status: status], else: [])

    with {:ok, %{items: runs, cursor: next}} <- Continuation.list_runs(scope, opts) do
      {:ok, Enum.map(runs, &run_row/1), next}
    end
  end

  defp store_error(:unavailable), do: "The Store is unavailable."
  defp store_error(:result_unconfirmed), do: "The Store result is unconfirmed."
  defp store_error(:unsupported_store_capability), do: "The Store does not support this listing."
  defp store_error(:invalid_scan), do: "The Store rejected the cursor. Start from the first page."
  defp store_error(:scope_mismatch), do: "Could not resolve a Store scoped to this namespace."

  defp store_error({:store_migration_required, 4}),
    do: "Apply PostgreSQL Store migration 4, then rebuild run headers."

  defp store_error(:run_header_missing),
    do: "Rebuild run headers with the configured Store."

  defp store_error(_), do: "Could not read the selected Store page."

  defp persistence(
         %{error: %{diagnostic: %{type: "store_migration_required", version: 4}}} = state
       ),
       do: show(state) <> " " <> store_error({:store_migration_required, 4})

  defp persistence(state), do: show(state)

  defp run_row(run) do
    %{
      id: show(run.id),
      status: run_status(run.status),
      revision: show(run.revision),
      updated_at: time(run.updated_at),
      pending: show(run.pending)
    }
  end

  def run_status(:executing), do: "executing (outcome unconfirmed)"
  def run_status(:uncertain), do: "uncertain (reconciliation required)"
  def run_status(status), do: show(status)

  def status(nil), do: nil
  def status(""), do: nil
  def status(value), do: Enum.find(@statuses, &(Atom.to_string(&1) == value))

  ## Run inspector

  def inspect_run(config, %{kind: kind, namespace: namespace, id: id} = target, deadline) do
    authorized_inspection(config[kind], namespace, deadline, fn scope ->
      fork? = config.inspector_actions != nil and config.inspector_actions.fork

      with {:ok, identity, inspection} <-
             Inspection.saved(kind, scope, id, config.content, target.binding, fork?) do
        {:ok, identity, Map.put(inspection, :budget, spend_budget(config.spend_budget, deadline))}
      end
    end)
  end

  def inspect_live(config, %{info: %{kind: :server, namespace: namespace}} = detail, deadline) do
    listing = config.conversations || config.continuations

    authorized_inspection(listing, namespace, deadline, fn _scope ->
      inspection = Inspection.live(detail, config.content)
      {:ok, nil, Map.put(inspection, :budget, spend_budget(config.spend_budget, deadline))}
    end)
  end

  def inspect_live(_config, _detail, _deadline), do: {:error, "The conversation is unavailable."}

  def inspector_action(config, target, source, operator, offer) do
    with {:ok, scope} <- inspection_scope(config[target.kind], target.namespace),
         true <- scope == elem(target.binding, 0) do
      InspectorActions.run(config.inspector_actions, scope, target, source, operator, offer)
    else
      :error -> {:error, :denied}
      false -> {:error, :selection_changed}
    end
  catch
    _, _ -> {:error, :action_failed}
  end

  defp inspection_scope(config, namespace) do
    with {:ok, allowed} <- namespaces(config),
         true <- namespace in allowed,
         {:ok, scope} <- resolve_scope(config, namespace) do
      {:ok, scope}
    else
      _ -> :error
    end
  end

  defp authorized_inspection(config, namespace, deadline, read) do
    fallback = {:error, "The inspector did not answer in time."}

    read_before(
      deadline,
      fn ->
        try do
          case inspection_scope(config, namespace) do
            {:ok, scope} -> read.(scope)
            :error -> {:error, "This namespace is unavailable for inspection."}
          end
        catch
          _, _ -> {:error, "Could not read the selected run or conversation."}
        end
      end,
      fallback
    )
  end

  ## Usage

  defp cache_hit_ratio(usage) do
    case Usage.cache_hit_ratio(usage) do
      {:ok, ratio} -> "#{Float.round(ratio * 100, 1)}%"
      :unknown -> "unknown"
    end
  end

  # Conversation usage on `node` by namespace. Unknown parts are never zero:
  # a sum with unknown parts is a lower bound.
  def usage(node, deadline \\ deadline()) do
    case list([kind: :server, node: node, limit: @usage_limit + 1], deadline) do
      {:ok, entries} ->
        {entries, rest} = Enum.split(entries, @usage_limit)
        capped? = rest != []

        rows =
          entries
          |> summaries(deadline, &summary/2)
          |> Enum.group_by(fn {entry, _} -> show(entry.namespace) end, fn {_, info} -> info end)
          |> Enum.map(fn {namespace, infos} -> usage_row(namespace, infos) end)
          |> Enum.sort_by(& &1.namespace)

        total = %{
          namespace: if(capped?, do: "Sample", else: "All"),
          count: length(entries),
          input: sum(rows, & &1.input),
          output: sum(rows, & &1.output),
          cost: sum(rows, & &1.cost),
          provenance: Enum.reduce(rows, MapSet.new(), &MapSet.union(&2, &1.provenance))
        }

        {:ok, rows, total, capped?}

      {:error, :unavailable} ->
        {:error, "The node did not answer."}
    end
  end

  defp usage_row(namespace, infos) do
    usages = Enum.map(infos, &usage_of/1)

    %{
      namespace: namespace,
      count: length(infos),
      input: sum(usages, &dimension(&1, :input)),
      output: sum(usages, &dimension(&1, :output)),
      cost: sum(usages, &cost_measure/1),
      provenance: provenance(usages)
    }
  end

  defp sum([], _measure), do: {:exact, 0}

  defp sum([first | rest], measure),
    do: Enum.reduce(rest, measure.(first), &add(&2, measure.(&1)))

  # A conversation that did not answer has an unknown usage, never zero.
  defp usage_of({:ok, %{usage: usage}}), do: usage
  defp usage_of(_), do: nil

  def show_usage_row(row) do
    %{
      namespace: row.namespace,
      count: row.count,
      input: measure(row.input),
      output: measure(row.output),
      cost: cents(row.cost),
      provenance: show_provenance(row.provenance)
    }
  end

  defp provenance(usages) do
    for %{accounting: %{"source" => source, "quality" => quality}} = usage <- usages,
        dimension(usage, :input) != :unknown or dimension(usage, :output) != :unknown,
        into: MapSet.new(),
        do: {quality, source}
  end

  defp show_provenance(provenance) do
    case Enum.sort(provenance) do
      [] ->
        "—"

      [{quality, source}] ->
        "#{String.capitalize(quality)} (#{source})"

      sources ->
        "Mixed (#{Enum.map_join(sources, ", ", fn {quality, source} -> "#{quality} / #{source}" end)})"
    end
  end

  @doc false
  # A measure is {:exact, n}, {:at_least, n} or :unknown.
  def dimension(nil, _), do: :unknown

  def dimension(usage, dimension) do
    value = Map.get(usage, :"#{dimension}_tokens")
    availability = get_in(usage.accounting || %{}, ["availability", "#{dimension}"])

    cond do
      not is_integer(value) -> :unknown
      availability in [nil, "available"] -> {:exact, value}
      availability == "partial" -> {:at_least, value}
      true -> :unknown
    end
  end

  def tokens(usage), do: add(dimension(usage, :input), dimension(usage, :output))

  def cost_measure(%{accounting: %{"cost" => cost}}) when is_map(cost) do
    case cost do
      %{"availability" => "available", "cents" => cents} when is_number(cents) ->
        {:exact, cents}

      %{"availability" => "partial", "subtotal_cents" => cents} when is_number(cents) ->
        {:at_least, cents}

      _ ->
        :unknown
    end
  end

  def cost_measure(_), do: :unknown

  def add(:unknown, :unknown), do: :unknown
  def add({_, a}, :unknown), do: {:at_least, a}
  def add(:unknown, {_, b}), do: {:at_least, b}
  def add({:exact, a}, {:exact, b}), do: {:exact, a + b}
  def add({_, a}, {_, b}), do: {:at_least, a + b}

  def measure(:unknown), do: "—"
  def measure({:exact, n}), do: Integer.to_string(n)
  def measure({:at_least, n}), do: "≥ #{n}"

  defp cost(usage), do: cents(cost_measure(usage))

  def usage_fields(usage) do
    [
      {"Input tokens", inspector_measure(dimension(usage, :input))},
      {"Output tokens", inspector_measure(dimension(usage, :output))},
      {"Token provenance", unknown(show_provenance(provenance([usage])))},
      {"Estimated cost", unknown(cost(usage))}
    ]
  end

  defp inspector_measure(value), do: unknown(measure(value))
  defp unknown("—"), do: "Unknown"
  defp unknown(value), do: value

  defp cents(:unknown), do: "—"
  defp cents({:exact, cents}), do: format_cents(cents)
  defp cents({:at_least, cents}), do: "≥ " <> format_cents(cents)

  defp format_cents(cents), do: :erlang.float_to_binary(cents / 1, decimals: 4) <> "¢"

  defp usage_line(usage) do
    "#{measure(dimension(usage, :input))} in, #{measure(dimension(usage, :output))} out"
  end

  ## Spend budget

  def spend_budget(nil, _deadline), do: nil

  def spend_budget(mfa, deadline) do
    fallback = {:error, "Spend budget unavailable"}
    read_before(deadline, fn -> read_balance(mfa, deadline, fallback) end, fallback)
  end

  defp read_balance({m, f, a}, deadline, fallback) do
    budget = apply(m, f, a)

    with timeout when timeout > 0 <- remaining(deadline),
         {:ok, balance} <- Budget.balance(budget, timeout: timeout) do
      {:ok, show_balance(balance)}
    else
      _ -> fallback
    end
  rescue
    _ -> fallback
  catch
    _, _ -> fallback
  end

  defp show_balance(balance) do
    charged =
      case balance do
        %{charged_cents: nil} -> "—"
        %{charged_cents: cents, partial?: true} -> "≥ #{cents}"
        %{charged_cents: cents} -> to_string(cents)
      end

    %{
      window: time(balance.window_start),
      limit: to_string(balance.limit_cents),
      held: to_string(balance.held_cents),
      charged: charged,
      coverage: if(balance.partial?, do: "Partial", else: "Complete")
    }
  end

  ## Formatting

  def show(nil), do: "—"
  def show(value) when is_binary(value), do: value
  def show(value) when is_atom(value) or is_integer(value), do: to_string(value)
  def show(value), do: short(value)

  # A storeless Session can use opaque host terms as participant IDs.
  defp participant(id) when is_atom(id) or is_integer(id), do: show(id)
  defp participant(id) when is_binary(id), do: if(String.valid?(id), do: id, else: "—")
  defp participant(_), do: "—"

  defp short(value) do
    text = inspect(value, limit: 12, printable_limit: 120, width: :infinity)
    if String.length(text) > 240, do: String.slice(text, 0, 239) <> "…", else: text
  end

  defp bytes(n) when is_integer(n) and n >= 1_048_576,
    do: :erlang.float_to_binary(n / 1_048_576, decimals: 1) <> " MiB"

  defp bytes(n) when is_integer(n) and n >= 1_024,
    do: :erlang.float_to_binary(n / 1_024, decimals: 1) <> " KiB"

  defp bytes(n) when is_integer(n), do: "#{n} B"
  defp bytes(_), do: "—"

  def time(ms) when is_integer(ms) do
    case DateTime.from_unix(ms, :millisecond) do
      {:ok, at} -> DateTime.to_iso8601(at)
      _ -> show(ms)
    end
  end

  def time(%DateTime{} = at), do: DateTime.to_iso8601(at)
  def time(other), do: show(other)
end
