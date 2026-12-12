defmodule ExAgent.Runtime do
  @moduledoc stability: :stable
  @moduledoc """
  Read-only inspection for trusted operators. Authorize callers in the host
  application before exposing these queries. Namespace filters select rows.

  **Stability — Stable.**

  Queries run on the process's node. By default events omit classified content
  and metadata, and approval arguments are redacted. A trusted host may supply
  `content: {:redact, {module, function, extra_args}}`. The callback receives
  the classified field name and value before its extra arguments. Its return
  value can cross the network. Failures become `:redaction_failed`.

  Version 1 maps evolve by adding keys. Start timestamps in index entries and
  current runs use Unix milliseconds. Byte counts use Erlang external size.
  Use these queries for diagnostics. OTP status summaries omit application
  metadata keys and shared state. Raw process inspection and host-provided
  logs remain privileged operations.
  """
  alias ExAgent.{Event, Options}
  alias ExAgent.Runtime.Index
  @kinds [:server, :session, :jobs]

  @type kind :: :server | :session | :jobs
  @type entry :: %{
          version: 1,
          kind: kind(),
          pid: pid(),
          node: node(),
          namespace: term(),
          id: String.t() | nil,
          started_at: integer()
        }
  @type content :: false | {:redact, {module(), atom(), list()}}

  @doc """
  List processes, optionally filtering by kind, namespace or node.

  The limit is 1–10,000 (default 500). The read uses a 1,000 ms timeout
  unless the caller supplies `:timeout`. A timed-out node is unavailable.
  """
  @spec list([
          {:kind, kind() | [kind()]}
          | {:limit, 1..10_000}
          | {:node, node()}
          | {:namespace, term()}
          | {:timeout, timeout()}
        ]) :: {:ok, [entry()]} | {:error, :unavailable}
  def list(opts \\ []) do
    opts =
      Options.validate!(opts, "Runtime.list", [
        :namespace,
        kind: @kinds,
        node: node(),
        limit: 500,
        timeout: 1_000
      ])

    kinds = if is_list(opts[:kind]), do: opts[:kind], else: [opts[:kind]]
    check!(Enum.all?(kinds, &(&1 in @kinds)), :kind)
    check!(is_atom(opts[:node]), :node)
    check!(opts[:limit] in 1..10_000, :limit)
    check_timeout!(opts[:timeout])

    case dispatch(opts[:node], :local_list, [kinds, opts], opts[:timeout]) do
      {:error, :timeout} -> {:error, :unavailable}
      result -> result
    end
  end

  @doc "Read an in-memory summary, optionally including up to 256 events after a cursor."
  @spec info(pid(), [
          {:events, 0..256}
          | {:after, Event.cursor() | nil}
          | {:timeout, timeout()}
          | {:content, content()}
        ]) :: {:ok, map()} | {:error, :timeout | :unavailable | {:cursor_expired, Event.cursor()}}
  def info(pid, opts \\ []) when is_pid(pid) do
    opts =
      Options.validate!(opts, "Runtime.info",
        events: 0,
        after: nil,
        content: false,
        timeout: 1_000
      )

    check!(opts[:events] in 0..256, :events)
    cursor = if opts[:after] != nil, do: Event.parse_cursor(opts[:after])
    check!(cursor != :error, :after)
    query(pid, {:info, opts[:events], cursor}, opts)
  end

  @doc """
  Read a Server's persisted pending items on demand. Each item has the
  conversation `:id`, the held invocation's opaque `:call_ref`, the fresh
  per-read `:operation_id` of `ExAgent.Continuation.pending/2`, `:tool`,
  `:decisions`, `:expires_at` and `:args` under the content policy.
  To act on an item, read the trusted request with `ExAgent.Server.pending/2`.
  """
  @spec pending(pid(), [{:timeout, timeout()} | {:content, content()}]) ::
          {:ok, [map()]} | {:error, term()}
  def pending(pid, opts \\ []) when is_pid(pid) do
    opts = Options.validate!(opts, "Runtime.pending", content: false, timeout: 1_000)
    query(pid, :pending, opts)
  end

  defp query(pid, operation, opts) do
    case opts[:content] do
      false -> :ok
      {:redact, {m, f, a}} when is_atom(m) and is_atom(f) and is_list(a) -> :ok
      _ -> Options.invalid!("Runtime", :content, "false or {:redact, {module, function, args}}")
    end

    timeout = opts[:timeout]
    check_timeout!(timeout)
    dispatch(node(pid), :local_query, [pid, operation, opts[:content], timeout], timeout)
  end

  defp check_timeout!(timeout),
    do: check!(timeout == :infinity or timeout in 0..4_294_967_295, :timeout)

  defp check!(valid, key), do: Options.check!(valid, "Runtime", key, "supported query value")

  defp dispatch(n, fun, args, timeout) do
    :erpc.call(n, __MODULE__, fun, args, timeout)
  catch
    :error, {:erpc, :timeout} -> {:error, :timeout}
    :error, _ -> {:error, :unavailable}
    :exit, _ -> {:error, :unavailable}
  end

  @doc false
  def local_list(kinds, opts), do: Index.list(kinds, opts)

  @doc false
  def local_query(pid, operation, policy, timeout) when node(pid) == node() do
    case {Index.kind(pid), operation} do
      {:server, :pending} ->
        with {:ok, items} <- GenServer.call(pid, :pending, timeout) do
          {:ok,
           Enum.map(items, fn item ->
             %{
               id: item.id,
               operation_id: item.operation_id,
               call_ref: item.call_ref,
               tool: item.tool_name,
               decisions: Map.get(item, :decisions, []),
               expires_at: item.expires_at,
               args: redact(policy, :args, item.args)
             }
           end)}
        else
          {:error, reason} when is_atom(reason) -> {:error, reason}
          _ -> {:error, :unavailable}
        end

      {kind, {:info, limit, cursor}} when kind in @kinds ->
        with {:ok, info} <- GenServer.call(pid, {:runtime_info, limit, cursor}, timeout) do
          {:ok, project_events(info, policy)}
        end

      _ ->
        {:error, :unavailable}
    end
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :unavailable}
  end

  defp project_events(%{events: %{items: _}} = info, policy) do
    update_in(
      info.events.items,
      &Enum.map(&1, fn event ->
        stripped = Event.strip_content(event)

        payload =
          if policy == false,
            do: stripped.payload,
            else: transform(stripped.payload, event.payload, policy)

        metadata =
          if policy == false,
            do: stripped.metadata,
            else: redact(policy, :metadata, event.metadata)

        %{stripped | payload: hide_causes(payload), metadata: metadata}
      end)
    )
  end

  defp project_events(info, _policy), do: info

  # UI diagnostics can contain an application-provided exception reason.
  # Descend only through the schema's error containers.
  @doc false
  def hide_causes(map) when is_map(map) do
    Enum.reduce([:result, :error, :persistence], Map.replace(map, :reason, :redacted), fn key,
                                                                                          acc ->
      case acc do
        %{^key => nested} when is_map(nested) -> Map.put(acc, key, hide_causes(nested))
        _ -> acc
      end
    end)
  end

  # Walk only fields retained by the event schema. Reinsert a redactor's
  # output only where strip_content replaced an existing value with nil.
  defp transform(clean, raw, policy) do
    Map.new(clean, fn {k, v} ->
      original = Map.get(raw, k)

      cond do
        v === original -> {k, v}
        is_nil(v) and ExAgent.Event.Export.content_field?(k) -> {k, redact(policy, k, original)}
        is_map(v) and is_map(original) -> {k, transform(v, original, policy)}
        true -> {k, v}
      end
    end)
  end

  defp redact(false, _, _), do: :redacted

  defp redact({:redact, {m, f, args}}, class, value) do
    apply(m, f, [class, value | args])
  catch
    _, _ -> :redaction_failed
  end

  @doc false
  def process_stats,
    do: Process.info(self(), [:memory, :message_queue_len, :reductions]) |> Map.new()

  @doc false
  def format_status(status, summary) do
    status
    |> Map.replace(:state, summary)
    |> Map.replace(:log, [])
    |> Map.replace(:message, :redacted)
    |> Map.replace(:reason, :redacted)
  end
end
