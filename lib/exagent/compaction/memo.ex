defmodule ExAgent.Compaction.Memo do
  @moduledoc """
  A bounded, host-supervised store that lets `ExAgent.Compaction.Summary` reuse
  its last summary instead of summarizing on every request.

      children = [{ExAgent.Compaction.Memo, name: MyApp.CompactionMemo, max_entries: 2_000}]

      %ExAgent.Compaction.Capability{
        compactor: ExAgent.Compaction.Summary,
        opts: [summarize: &my_summarize/1, memo: MyApp.CompactionMemo]
      }

  Each entry holds one summary text and a SHA-256 digest of the messages it
  replaced, keyed by a digest of the conversation's first message. Conversations
  with the same first message share an entry. Reuse requires the covered
  messages to match at the same positions and to remain the earliest messages
  eligible for summarization. Callers sharing the
  store can then receive the same summary even if their summarizers differ.
  Use a separate store for each summarization policy and version. When
  `:max_entries` (default `1024`) is exceeded, the oldest conversation is evicted.
  Entries live in memory only: after a restart the next compaction summarizes
  once and stores a new entry. Summaries can contain conversation content; size
  the store, and its process ownership, like any other in-memory cache of it.
  """

  use Agent

  @default_max 1024

  @doc """
  Start the store with optional `:name` and `:max_entries` (a positive integer).
  Unknown or duplicate options raise `ArgumentError` before the store starts.
  """
  def start_link(opts \\ []) do
    unless Keyword.keyword?(opts),
      do: raise(ArgumentError, "Compaction.Memo options must be a keyword list")

    {max, agent_opts} =
      case Keyword.validate(opts, [:name, max_entries: @default_max]) do
        {:ok, validated} ->
          Keyword.pop!(validated, :max_entries)

        {:error, keys} ->
          raise ArgumentError, "unknown or duplicate Compaction.Memo options: #{inspect(keys)}"
      end

    unless is_integer(max) and max > 0,
      do: raise(ArgumentError, "expected :max_entries to be a positive integer")

    Agent.start_link(fn -> {max, %{}, :queue.new()} end, agent_opts)
  end

  @doc false
  # Never raises: an unavailable store means "no stored summary".
  def fetch(memo, key, deadline \\ nil) do
    with_timeout(deadline, nil, fn timeout ->
      Agent.get(memo, fn {_max, entries, _order} -> Map.get(entries, key) end, timeout)
    end)
  end

  @doc false
  def store(memo, key, value, deadline \\ nil) do
    with_timeout(deadline, :ok, fn timeout ->
      Agent.update(
        memo,
        fn {max, entries, order} ->
          order = if Map.has_key?(entries, key), do: order, else: :queue.in(key, order)
          evict(max, Map.put(entries, key, value), order)
        end,
        timeout
      )
    end)
  end

  defp with_timeout(deadline, fallback, call) do
    case ExAgent.ExecutionScope.remaining_timeout(deadline, 5_000) do
      0 -> fallback
      timeout -> call.(timeout)
    end
  catch
    :exit, _ -> fallback
  end

  @doc "Number of stored conversations."
  def size(memo), do: Agent.get(memo, fn {_, entries, _} -> map_size(entries) end)

  defp evict(max, entries, order) when map_size(entries) <= max, do: {max, entries, order}

  defp evict(max, entries, order) do
    {{:value, oldest}, order} = :queue.out(order)
    evict(max, Map.delete(entries, oldest), order)
  end
end
