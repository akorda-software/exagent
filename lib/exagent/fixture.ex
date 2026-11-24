defmodule ExAgent.Fixture do
  @moduledoc """
  A per-case model cassette. Open in replay mode by default. Close after the
  last request to commit an explicit recording and release its process.
  """
  alias ExAgent.{Message, Options}
  alias ExAgent.Continuation.Record
  alias ExAgent.Message.Response
  @limit 32 * 1024 * 1024
  @max_entries 1024
  @guard {__MODULE__, :allowed}
  defstruct [
    :pid,
    :mode,
    :redact_request,
    :redact_response,
    :store_requests,
    attempt: 1,
    section: "interactions"
  ]

  @type t :: %__MODULE__{}
  @doc false
  def valid?(%__MODULE__{pid: pid, mode: mode})
      when is_pid(pid) and mode in [:record, :record_missing, :replay], do: Process.alive?(pid)

  def valid?(_), do: false

  def deny_live_models(opts \\ []) do
    Options.validate!(opts, "deny_live_models", [:allow])
    allow = Keyword.get(opts, :allow, [ExAgent.Models.Test, ExAgent.Models.Fallback])

    Options.check!(
      is_list(allow) and Enum.all?(allow, &is_atom/1),
      "deny_live_models",
      :allow,
      "model modules"
    )

    :persistent_term.put(@guard, allow)
  end

  def allow_live_models do
    :persistent_term.erase(@guard)
    :ok
  end

  @doc false
  def allowed, do: :persistent_term.get(@guard, nil)

  def open(path, opts \\ []) do
    Options.validate!(opts, "Fixture.open", [
      :mode,
      :redact_request,
      :redact_response,
      :store_requests,
      :case
    ])

    mode = Keyword.get(opts, :mode, :replay)

    Options.check!(
      mode in [:record, :replay, :record_missing],
      "Fixture.open",
      :mode,
      "a fixture mode"
    )

    for k <- [:redact_request, :redact_response],
        Keyword.has_key?(opts, k),
        do: Options.check!(is_function(opts[k], 1), "Fixture.open", k, "a unary function")

    store = Keyword.get(opts, :store_requests, false)
    Options.check!(is_boolean(store), "Fixture.open", :store_requests, "a boolean")
    name = Keyword.get(opts, :case, Path.basename(path))

    with {:ok, attempts} <- load_file(path, mode, name),
         {:ok, pid} <-
           Agent.start_link(fn ->
             %{
               path: path,
               name: name,
               original: attempts,
               remaining: attempts,
               used: %{},
               bytes: 0,
               hits: 0,
               recorded: 0,
               misses: 0,
               failed: false
             }
           end) do
      {:ok,
       %__MODULE__{
         pid: pid,
         mode: mode,
         store_requests: store,
         redact_request: opts[:redact_request],
         redact_response: opts[:redact_response]
       }}
    end
  end

  defp load_file(_, :record, _), do: {:ok, %{}}

  defp load_file(path, mode, name) do
    with {:ok, io} <- File.open(path, [:read, :binary]) do
      try do
        case IO.binread(io, @limit + 1) do
          data when is_binary(data) and byte_size(data) > @limit ->
            {:error, {:fixture_limit, :bytes}}

          data when is_binary(data) ->
            decode(data, name)

          _ ->
            {:error, :invalid_fixture}
        end
      after
        File.close(io)
      end
    else
      {:error, :enoent} when mode == :record_missing -> {:ok, %{}}
      {:error, :enoent} -> {:error, :fixture_missing}
      error -> error
    end
  end

  defp decode(data, name) do
    with {:ok, %{"format" => "exagent.fixture", "version" => v} = doc} <- Jason.decode(data) do
      cond do
        v !== 1 ->
          {:error, {:unsupported_fixture_version, v}}

        not Record.exact?(doc, ~w(format version exagent recorded_at case attempts)) or
          not is_binary(doc["exagent"]) or not is_binary(doc["recorded_at"]) or
          doc["case"] != name or not is_list(doc["attempts"]) ->
          {:error, :invalid_fixture}

        true ->
          decode_attempts(doc["attempts"])
      end
    else
      _ -> {:error, :invalid_fixture}
    end
  end

  defp decode_attempts(rows) do
    Enum.reduce_while(Enum.with_index(rows, 1), {:ok, %{}}, fn {row, i}, {:ok, acc} ->
      with true <- Record.exact?(row, ~w(attempt interactions grading)) and row["attempt"] === i,
           true <- is_list(row["interactions"]) and is_list(row["grading"]),
           entries = row["interactions"] ++ row["grading"],
           true <- length(entries) <= @max_entries || {:limit, :interactions},
           true <- Enum.all?(entries, &valid_entry?/1) do
        {:cont, {:ok, Map.put(acc, i, Map.delete(row, "attempt"))}}
      else
        {:limit, key} -> {:halt, {:error, {:fixture_limit, key}}}
        _ -> {:halt, {:error, :invalid_fixture}}
      end
    end)
  end

  defp valid_entry?(e) do
    (Record.exact?(e, ~w(fingerprint response)) or
       (Record.exact?(e, ~w(fingerprint response request)) and is_map(e["request"]))) and
      is_binary(e["fingerprint"]) and Regex.match?(~r/\A[a-f0-9]{64}\z/, e["fingerprint"]) and
      match?({:ok, [%Response{}]}, Message.from_json(Jason.encode!([e["response"]])))
  end

  defp empty, do: %{"interactions" => [], "grading" => []}
  @doc false
  def attempt(f, i) do
    Agent.get_and_update(f.pid, fn s ->
      if f.mode == :replay and not Map.has_key?(s.original, i) do
        {{:error, :fixture_missing}, s}
      else
        {{:ok, %{f | attempt: i}}, %{s | used: Map.put_new(s.used, i, empty())}}
      end
    end)
  end

  @doc false
  def abort(f), do: Agent.update(f.pid, &%{&1 | failed: true})

  def close(f) do
    s = Agent.get(f.pid, & &1)
    Agent.stop(f.pid)

    pruned =
      for {_, sections} <- s.remaining,
          {_, entries} <- sections,
          reduce: 0,
          do: (n -> n + length(entries))

    result =
      cond do
        s.failed or (f.mode != :replay and s.misses != s.recorded) -> {:error, :not_written}
        f.mode == :replay -> :ok
        true -> write(s)
      end

    with :ok <- result do
      {:ok,
       %{
         hits: s.hits,
         recorded: s.recorded,
         misses: s.misses,
         pruned: if(f.mode == :record_missing, do: pruned, else: 0)
       }}
    end
  end

  defp write(s) do
    attempts = s.used |> Enum.sort() |> Enum.map(fn {i, row} -> Map.put(row, "attempt", i) end)

    doc = %{
      format: "exagent.fixture",
      version: 1,
      exagent: to_string(Application.spec(:exagent, :vsn)),
      recorded_at: DateTime.to_iso8601(DateTime.utc_now()),
      case: s.name,
      attempts: attempts
    }

    bytes = Jason.encode!(doc)
    tmp = s.path <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

    try do
      with true <- byte_size(bytes) <= @limit || {:error, {:fixture_limit, :bytes}},
           :ok <- File.mkdir_p(Path.dirname(s.path)),
           :ok <- File.write(tmp, bytes, [:exclusive]),
           do: File.rename(tmp, s.path)
    after
      File.rm(tmp)
    end
  end

  @doc false
  def lookup(f, req, fp) do
    Agent.get_and_update(f.pid, fn s ->
      path = [f.attempt, f.section]
      entries = get_in(s.remaining, path) || []

      case Enum.find_index(entries, &(&1["fingerprint"] == fp)) do
        nil when f.mode == :replay ->
          {{:error,
            {:fixture_miss,
             %{fingerprint: fp, nearest: nearest(req, get_in(s.original, path) || [])}}},
           %{s | misses: s.misses + 1}}

        nil ->
          {:record, %{s | misses: s.misses + 1}}

        idx ->
          {entry, rest} = List.pop_at(entries, idx)
          s = %{s | remaining: put_in(s.remaining, path, rest)}
          append(%{s | hits: s.hits + 1}, f, entry, {:ok, entry})
      end
    end)
  end

  defp nearest(req, entries) do
    entries
    |> Enum.filter(&is_map(&1["request"]))
    |> Enum.map(&diff(req, &1["request"], ""))
    |> Enum.min_by(&length/1, fn -> [] end)
    |> List.first()
  end

  defp diff(a, b, _) when a === b, do: []
  defp diff(a, b, path) when is_list(a) and is_list(b), do: diff(index(a), index(b), path)

  defp diff(a, b, path) when is_map(a) and is_map(b) do
    (Map.keys(a) ++ Map.keys(b))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.flat_map(fn k ->
      next = path <> "/" <> (k |> String.replace("~", "~0") |> String.replace("/", "~1"))
      diff(Map.get(a, k, :missing), Map.get(b, k, :missing), next)
    end)
  end

  defp diff(_, _, path), do: [path]
  defp index(l), do: l |> Enum.with_index() |> Map.new(fn {v, i} -> {to_string(i), v} end)

  defp append(s, f, e, reply) do
    row = Map.get(s.used, f.attempt, empty())

    if length(row["interactions"]) + length(row["grading"]) >= @max_entries do
      {{:error, {:fixture_limit, :interactions}}, %{s | failed: true}}
    else
      {reply, %{s | used: Map.put(s.used, f.attempt, Map.update!(row, f.section, &(&1 ++ [e])))}}
    end
  end

  @doc false
  def save_entry(f, e) do
    Agent.get_and_update(f.pid, fn s ->
      bytes = s.bytes + IO.iodata_length(Jason.encode_to_iodata!(e))

      if bytes > @limit do
        {{:error, {:fixture_limit, :bytes}}, %{s | failed: true}}
      else
        append(%{s | recorded: s.recorded + 1, bytes: bytes}, f, e, :ok)
      end
    end)
  end
end
