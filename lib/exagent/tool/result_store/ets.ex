defmodule ExAgent.Tool.ResultStore.ETS do
  @moduledoc stability: :candidate
  @moduledoc """
  A host-supervised, private ETS result store. Limits apply across all runs
  using this instance. Oldest writes are evicted first. Reads do not extend
  the TTL. An entry larger than the byte budget is rejected without eviction.

  **Stability — Candidate.**

      children = [{ExAgent.Tool.ResultStore.ETS, name: MyApp.ToolResults}]

  Options are `:max_bytes` (total content bytes, default 8 MiB),
  `:max_entries` (default 256), `:ttl_ms` (default 300,000, up to
  4,294,967,295), and an optional local registered `:name`.
  Stopping the owner releases its table and all stored content.
  Reads enforce expiry immediately. The periodic sweep reclaims idle expired
  entries within one additional TTL interval.
  """
  use GenServer
  @behaviour ExAgent.Tool.ResultStore
  alias ExAgent.Options

  @doc "Start a result store linked to the caller."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    label = "Tool.ResultStore.ETS"

    opts =
      Options.validate!(opts, label, [
        :name,
        max_bytes: 8_388_608,
        max_entries: 256,
        ttl_ms: 300_000
      ])

    for key <- [:max_bytes, :max_entries, :ttl_ms] do
      Options.check!(is_integer(opts[key]) and opts[key] > 0, label, key, "a positive integer")
    end

    Options.check!(
      opts[:ttl_ms] <= 4_294_967_295,
      label,
      :ttl_ms,
      "a timer interval in milliseconds"
    )

    Options.check!(
      is_atom(opts[:name]) and opts[:name] not in [true, false, :undefined],
      label,
      :name,
      "a local registered name"
    )

    {name, opts} = Keyword.pop(opts, :name)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @impl true
  def put(store, scope, ref, text) do
    GenServer.call(store, {:put, key(scope, ref), text})
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @impl true
  def fetch(store, scope, ref) do
    GenServer.call(store, {:fetch, key(scope, ref)})
  catch
    :exit, {:noproc, _} -> {:error, :expired}
    :exit, _ -> {:error, :unavailable}
  end

  @impl true
  @doc false
  def erase_run(store, scope),
    do: GenServer.call(store, {:erase_run, :crypto.hash(:sha256, scope)})

  # The entry cap bounds index overhead even with application-supplied scopes.
  defp key(scope, ref), do: {:crypto.hash(:sha256, scope), :crypto.hash(:sha256, ref)}

  @impl GenServer
  def format_status(status), do: ExAgent.Runtime.format_status(status, :redacted)

  @impl true
  def init(opts) do
    Process.send_after(self(), :sweep, opts[:ttl_ms])

    {:ok,
     %{
       table: :ets.new(__MODULE__, [:set, :private]),
       order: :queue.new(),
       count: 0,
       bytes: 0,
       opts: Map.new(opts)
     }}
  end

  @impl true
  def handle_call({:put, key, text}, _, state) do
    size = byte_size(text)
    now = System.monotonic_time(:millisecond)

    cond do
      size > state.opts.max_bytes ->
        {:reply, {:error, :too_large}, state}

      :ets.member(state.table, key) ->
        {:reply, {:error, :unavailable}, state}

      true ->
        state = trim(state, now, 1, size)
        :ets.insert(state.table, {key, ExAgent.Retention.detach_binary(text)})
        entry = {now + state.opts.ttl_ms, key, size}

        {:reply, :ok,
         %{
           state
           | order: :queue.in(entry, state.order),
             count: state.count + 1,
             bytes: state.bytes + size
         }}
    end
  end

  def handle_call({:fetch, key}, _, state) do
    state = trim(state, System.monotonic_time(:millisecond), 0, 0)

    reply =
      case :ets.lookup(state.table, key) do
        [{^key, text}] -> {:ok, text}
        [] -> {:error, :expired}
      end

    {:reply, reply, state}
  end

  def handle_call({:erase_run, scope}, _, state) do
    {removed, retained} =
      state.order
      |> :queue.to_list()
      |> Enum.split_with(fn {_, {run, _}, _} -> run == scope end)

    for {_, key, _} <- removed, do: :ets.delete(state.table, key)
    removed_bytes = Enum.reduce(removed, 0, fn {_, _, size}, total -> total + size end)

    {:reply, :deleted,
     %{
       state
       | order: :queue.from_list(retained),
         count: state.count - length(removed),
         bytes: state.bytes - removed_bytes
     }}
  end

  @impl true
  def handle_info(:sweep, state) do
    state = trim(state, System.monotonic_time(:millisecond), 0, 0)
    Process.send_after(self(), :sweep, state.opts.ttl_ms)
    {:noreply, state}
  end

  defp trim(state, now, count, bytes) do
    case :queue.out(state.order) do
      {{:value, {deadline, key, size}}, rest}
      when deadline <= now or
             state.count + count > state.opts.max_entries or
             state.bytes + bytes > state.opts.max_bytes ->
        :ets.delete(state.table, key)

        trim(
          %{state | order: rest, count: state.count - 1, bytes: state.bytes - size},
          now,
          count,
          bytes
        )

      _ ->
        state
    end
  end
end
