defmodule ExAgent.Coordination.Journal do
  @moduledoc stability: :candidate
  @moduledoc """
  A local, volatile history of `ExAgent.Coordination.Signal` envelopes in
  receive order, with bounded cursors, causal tracing and one-shot notices.

  **Stability — Candidate.**

      children = [
        {ExAgent.Coordination.Bus, name: MyApp.Bus},
        {ExAgent.Coordination.Journal, name: MyApp.Journal, bus: MyApp.Bus}
      ]

      {:ok, entries, cursor} =
        ExAgent.Coordination.Journal.events_since(MyApp.Journal, :origin, "order.*", 50)

  Supervise the journal after its Bus, preferably with `:rest_for_one`. It
  subscribes to `"**"` as an ordinary PID. Inspect its Bus receipt for `:busy`;
  only admitted sends can reach the journal. A Bus receipt acknowledges a send,
  while a journal notice follows recording. Restarting either process starts a
  new cursor epoch.

  The private ordered ETS ring stores at most `:max_entries` envelopes and
  `:max_bytes` of uncompressed external-term binaries. ETS bookkeeping and
  transient encoding/decoding have additional costs. An envelope too large to
  admit by the external-size estimate creates a gap through its sequence and
  expires earlier cursors. See
  [Read recent signals and resume a consumer](signals.md#read-recent-signals-and-resume-a-consumer).
  """

  use GenServer
  alias ExAgent.{Options, Telemetry}
  alias ExAgent.Coordination.{Bus, Router, Signal}

  @start_opts [
    :bus,
    :name,
    max_entries: 1_000,
    max_bytes: 8_388_608,
    max_message_queue_len: 64,
    max_watchers: 128
  ]
  @filters [:correlation_id, :causation_id]
  @type cursor :: {String.t(), non_neg_integer()}
  @type entry :: {cursor(), Signal.t()}

  @doc "Starts a journal subscribed to the given local Bus PID or registered name."
  @doc validated_options: {@start_opts, [:bus]}
  def start_link(opts) do
    opts = Options.validate!(opts, "Coordination.Journal", @start_opts, [:bus])
    bus = opts[:bus]

    Options.check!(
      (is_pid(bus) and node(bus) == node()) or
        (is_atom(bus) and bus not in [nil, false, true, :undefined]),
      "Coordination.Journal",
      :bus,
      "a local Bus PID or registered name"
    )

    for key <- [:max_entries, :max_bytes, :max_message_queue_len, :max_watchers],
        do: positive!(opts[key], key)

    if Keyword.has_key?(opts, :name),
      do: Options.ets_name!(Keyword.take(opts, [:name]), __MODULE__)

    GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  end

  @doc "Identifies a supervised journal by name, or by this module for an unnamed journal."
  def child_spec(opts),
    do: %{id: Keyword.get(opts, :name, __MODULE__), start: {__MODULE__, :start_link, [opts]}}

  @doc """
  Reads matching entries strictly after a cursor. Returns
  `{:ok, [{cursor, signal}], scanned_through}` in receive order. Save
  `scanned_through` after processing a page, including empty filtered pages.
  A full page may have a successor. Both optional ID filters are exact.

  `:origin` starts at sequence zero in the current epoch and detects
  eviction. `:oldest` explicitly starts at the first retained entry.
  A foreign epoch, gap, or position outside the retained range returns
  `{:error, :cursor_expired}`. The per-entry cursor can be committed with
  the consumer's business update.
  """
  @doc validated_options: {@filters, []}
  @spec events_since(
          GenServer.server(),
          cursor() | :origin | :oldest,
          String.t(),
          pos_integer(),
          keyword()
        ) ::
          {:ok, [entry()], cursor()} | {:error, :cursor_expired | :invalid_pattern}
  def events_since(journal, cursor, pattern, limit, opts \\ []) do
    opts = Options.validate!(opts, "Coordination.Journal.events_since", @filters)

    for {key, value} <- opts do
      Options.check!(
        is_binary(value) and byte_size(value) > 0,
        "Coordination.Journal",
        key,
        "a nonempty string"
      )
    end

    positive!(limit, :limit)

    with :ok <- pattern(pattern),
         do: GenServer.call(journal, {:read, cursor, pattern, limit, opts})
  end

  @doc """
  Returns `{:ok, signals, stop}` for at most `limit` signals, ancestors first.
  Starts at the newest retained occurrence of the ID and follows causation
  to the nearest earlier occurrence of each parent. A single backwards walk
  of the bounded ring terminates at `:root`, `:missing` or `:limit`.
  """
  def trace_chain(journal, signal_id, limit) do
    positive!(limit, :limit)

    Options.check!(
      is_binary(signal_id) and signal_id != "",
      "Coordination.Journal",
      :signal_id,
      "a nonempty string"
    )

    GenServer.call(journal, {:trace, signal_id, limit})
  end

  @doc """
  Arms a one-shot notice for a local PID. Re-arming the same PID/pattern is
  idempotent. The next matching append sends `{:journal, journal_pid, cursor}`
  after updating the ring (including an oversized gap). The notice carries
  no payload. Arm before draining pages, then wait for a notice and repeat.
  Watcher death releases the slot. At capacity returns `{:error, :max_watchers}`.
  """
  def subscribe(journal, pattern, pid) do
    Options.check!(
      is_pid(pid) and node(pid) == node(),
      "Coordination.Journal",
      :pid,
      "a local PID"
    )

    with :ok <- pattern(pattern), do: GenServer.call(journal, {:watch, {pid, pattern}})
  end

  defp pattern(pattern),
    do: if(Router.valid_pattern?(pattern), do: :ok, else: {:error, :invalid_pattern})

  defp positive!(n, key),
    do: Options.check!(is_integer(n) and n > 0, "Coordination.Journal", key, "a positive integer")

  @impl true
  def init(opts) do
    bus = GenServer.whereis(opts[:bus])

    if bus do
      ref = Process.monitor(bus)

      case Bus.subscribe(bus, "**",
             pid: self(),
             max_message_queue_len: opts[:max_message_queue_len]
           ) do
        {:ok, _} ->
          {:ok,
           %{
             bus_ref: ref,
             table: :ets.new(__MODULE__, [:ordered_set, :private]),
             epoch: Base.encode16(:crypto.strong_rand_bytes(16)),
             head: 0,
             floor: 0,
             bytes: 0,
             max_entries: opts[:max_entries],
             max_bytes: opts[:max_bytes],
             watchers: %{},
             max_watchers: opts[:max_watchers]
           }}

        {:error, reason} ->
          {:stop, reason}
      end
    else
      {:stop, :not_running}
    end
  end

  @impl true
  def handle_call({:read, cursor, pattern, limit, filters}, _from, state) do
    seq =
      case cursor do
        :origin -> 0
        :oldest -> state.floor
        {epoch, n} when epoch == state.epoch and is_integer(n) -> n
        _ -> -1
      end

    result =
      if seq in state.floor..state.head do
        read(state, seq, pattern, limit, filters, [])
      else
        {:error, :cursor_expired}
      end

    {:reply, result, state}
  end

  def handle_call({:trace, id, limit}, _from, state),
    do: {:reply, trace(state, state.head, id, limit, []), state}

  def handle_call({:watch, {pid, _} = key}, _from, state) do
    cond do
      Map.has_key?(state.watchers, key) ->
        {:reply, :ok, state}

      map_size(state.watchers) >= state.max_watchers ->
        {:reply, {:error, :max_watchers}, state}

      true ->
        ref = Process.monitor(pid, tag: {:watcher, key})
        {:reply, :ok, %{state | watchers: Map.put(state.watchers, key, ref)}}
    end
  end

  @impl true
  def handle_info({:signal, %Signal{} = signal}, state) do
    if Signal.valid?(signal), do: {:noreply, append(state, signal)}, else: {:noreply, state}
  end

  def handle_info({{:watcher, key}, ref, :process, _, _}, state) do
    if state.watchers[key] == ref,
      do: {:noreply, %{state | watchers: Map.delete(state.watchers, key)}},
      else: {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{bus_ref: ref} = state),
    do: {:stop, :shutdown, state}

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def format_status(status), do: ExAgent.Runtime.format_status(status, :redacted)

  defp append(state, signal) do
    seq = state.head + 1
    previous_floor = state.floor

    {state, outcome} =
      if :erlang.external_size(signal) > state.max_bytes do
        :ets.delete_all_objects(state.table)
        {%{state | head: seq, floor: seq, bytes: 0}, :oversized}
      else
        encoded = :erlang.term_to_binary(signal)
        state = trim(%{state | head: seq, bytes: state.bytes + byte_size(encoded)})
        true = :ets.insert(state.table, {seq, encoded})
        {state, :recorded}
      end

    Telemetry.execute(
      [:coordination, :journal, :append],
      %{entries: seq - state.floor, bytes: state.bytes, expired: state.floor - previous_floor},
      %{outcome: outcome}
    )

    Enum.reduce(state.watchers, state, fn {{pid, pattern} = key, ref}, acc ->
      if Router.matches?(signal.type, pattern) do
        Process.demonitor(ref, [:flush])
        send(pid, {:journal, self(), {state.epoch, seq}})
        %{acc | watchers: Map.delete(acc.watchers, key)}
      else
        acc
      end
    end)
  end

  defp trim(state)
       when state.bytes <= state.max_bytes and state.head - state.floor <= state.max_entries,
       do: state

  defp trim(state) do
    seq = state.floor + 1
    [{^seq, bytes}] = :ets.take(state.table, seq)
    trim(%{state | floor: seq, bytes: state.bytes - byte_size(bytes)})
  end

  defp read(state, seq, _, limit, _, acc) when seq == state.head or limit == 0,
    do: {:ok, Enum.reverse(acc), {state.epoch, seq}}

  defp read(state, seq, pattern, limit, filters, acc) do
    next = seq + 1
    signal = signal_at(state, next)

    if Router.matches?(signal.type, pattern) and
         Enum.all?(filters, fn {k, v} -> Map.fetch!(signal, k) == v end),
       do: read(state, next, pattern, limit - 1, filters, [{{state.epoch, next}, signal} | acc]),
       else: read(state, next, pattern, limit, filters, acc)
  end

  defp trace(_, _, nil, _, acc), do: {:ok, acc, :root}
  defp trace(_, _, _, 0, acc), do: {:ok, acc, :limit}
  defp trace(state, seq, _, _, acc) when seq <= state.floor, do: {:ok, acc, :missing}

  defp trace(state, seq, id, left, acc) do
    s = signal_at(state, seq)

    if s.id == id,
      do: trace(state, seq - 1, s.causation_id, left - 1, [s | acc]),
      else: trace(state, seq - 1, id, left, acc)
  end

  defp signal_at(state, seq),
    do: :ets.lookup_element(state.table, seq, 2) |> :erlang.binary_to_term()
end
