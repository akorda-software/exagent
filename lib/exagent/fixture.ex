defmodule ExAgent.Fixture do
  @moduledoc stability: :candidate
  @moduledoc """
  A per-case model cassette, recorded and replayed at the `ExAgent.Model`
  dispatch, never on the wire.

  **Stability — Candidate.**

  Pass an open fixture to `ExAgent.run/3` or `ExAgent.run_stream/3` as
  `fixture:`. It belongs to the run's execution scope, so every descendant uses
  it: `ExAgent.run_child/4` (delegation, `ExAgent.Judge.output_validator/1`,
  Advisor), workflow steps given `root_options: [fixture: f]`, and the runs that
  an `:approve` callback or a compaction summarizer starts synchronously with
  `ExAgent.run/3` while the run executes.

  Each request is matched by a SHA-256 fingerprint of its canonical form: the
  model's system, name and static `ExAgent.Model.continuation_binding/1` (for
  ReqLLM: endpoint, profile, reasoning mode and effort, routing), the messages
  without timestamps, identifiers of the run or usage, the instructions, tool
  definitions, output configuration and every model setting except `:timeout`.
  Stream and buffered requests share recordings. Enable `:stream_events`
  when recording to replay the captured sequence as well as the terminal.
  Since v3, each entry also has a path and a 1-based ordinal for that
  fingerprint on that path. Flow and Composition supply the workflow identity
  and step ID. In v4, `with_label/2` distinguishes independent roots and
  appends child labels to the inherited path in `ExAgent.run_child/4`.

  `:replay` never calls a model. An unrecorded request fails with
  `%ExAgent.RequestError{provider: :fixture, reason: {:fixture_miss, %{fingerprint: fp, nearest: pointer}}}`.
  A fingerprint shared by independent runs on the same path, or by multiple
  rows without a path in a v1/v2 cassette, fails with
  `{:fixture_ambiguous, %{fingerprint: fp}}`. Eval treats it as a replay error.
  `:record` calls every model and replaces the file on `close/1`;
  `:record_missing` calls models only for unmatched requests and drops unused
  entries. A recording whose request fails is not written.

  Close the fixture after the last request to commit a recording and release
  its process.
  """
  alias ExAgent.{Message, Options}
  alias ExAgent.Continuation.Record
  alias ExAgent.Fixture.StreamEvents
  alias ExAgent.Message.Response
  alias ExAgent.Tool.JSON
  @version 4
  @identity_version 3
  @limit 32 * 1024 * 1024
  @max_entries 1024
  @guard {__MODULE__, :allowed}
  @ambient {__MODULE__, :ambient}
  defstruct [
    :pid,
    :mode,
    :redact_request,
    :redact_response,
    :store_requests,
    :stream_events,
    :tool_stubs,
    :label,
    :owner,
    :root_label,
    path: [],
    child_path: [],
    attempt: 1,
    section: "interactions"
  ]

  @type t :: %__MODULE__{}
  @type mode :: :replay | :record | :record_missing
  @type stats :: %{
          hits: non_neg_integer(),
          recorded: non_neg_integer(),
          misses: non_neg_integer(),
          pruned: non_neg_integer()
        }

  @doc false
  def valid?(%__MODULE__{pid: pid, mode: mode, tool_stubs: stubs})
      when is_pid(pid) and mode in [:record, :record_missing, :replay],
      do: Process.alive?(pid) and (is_nil(stubs) or ExAgent.Testing.valid?(stubs))

  def valid?(_), do: false

  @doc """
  Return a labeled view of an open fixture.

  Use stable labels for roots or sibling runs that may issue identical
  requests. Pass the view as `fixture:` in recording and replay, or in a
  workflow's `:root_options` to label its root. `ExAgent.run_child/4` appends
  the label when the view belongs to the fixture inherited from its parent.
  The label is written to the cassette and must be a non-empty UTF-8 string
  of at most 512 bytes.
  """
  @spec with_label(t(), String.t()) :: t()
  def with_label(f, label) do
    Options.check!(valid?(f), "Fixture.with_label", :fixture, "an open ExAgent.Fixture")
    Options.check!(Record.text?(label), "Fixture.with_label", :label, "1 to 512 UTF-8 bytes")
    %{f | label: label}
  end

  @doc false
  def in_scope(nil, _, _), do: nil

  def in_scope(f, run_id, step_path) do
    %{
      f
      | owner: run_id,
        path: step_path || f.path,
        root_label: f.label || f.root_label,
        label: nil
    }
  end

  @doc false
  def child_scope(
        %__MODULE__{pid: pid} = parent,
        %__MODULE__{pid: pid, label: label},
        run_id,
        nil
      )
      when is_binary(label),
      do: %{parent | owner: run_id, child_path: parent.child_path ++ ["child", label]}

  def child_scope(parent, _view, run_id, step_path), do: in_scope(parent, run_id, step_path)

  @doc false
  def step_path(%{"flow_definition_version" => schema, "id" => id, "version" => version}, step)
      when schema in [1, 2],
      do: ["flow", id, version, step]

  def step_path(%{"composition_definition_version" => 1, "id" => id, "version" => version}, step),
    do: ["composition", id, version, step]

  @doc """
  Reject every model dispatch outside a fixture, VM-wide, before any IO.

  A model whose module is not in `:allow` fails with
  `%ExAgent.RequestError{provider: :fixture, reason: :live_model_denied}`.
  The default allowlist is `ExAgent.Models.Test` and `ExAgent.Models.Fallback`,
  whose candidates are checked one by one. Replayed requests never reach the
  guard. Calling it again replaces the allowlist and keeps the count of
  `denials/0`. Use it in `test_helper.exs` or before a programmatic replay.
  """
  @spec deny_live_models(keyword()) :: :ok
  def deny_live_models(opts \\ []) do
    Options.validate!(opts, "deny_live_models", [:allow])
    allow = Keyword.get(opts, :allow, [ExAgent.Models.Test, ExAgent.Models.Fallback])

    Options.check!(
      is_list(allow) and Enum.all?(allow, &is_atom(&1)),
      "deny_live_models",
      :allow,
      "model modules"
    )

    counter =
      case :persistent_term.get(@guard, nil) do
        {_, counter} -> counter
        nil -> :counters.new(1, [:atomics])
      end

    :persistent_term.put(@guard, {allow, counter})
  end

  @doc "Remove the guard of `deny_live_models/1` and reset `denials/0`."
  @spec allow_live_models() :: :ok
  def allow_live_models do
    :persistent_term.erase(@guard)
    :ok
  end

  @doc """
  The number of model dispatches the guard rejected since
  `deny_live_models/1` first installed it (`0` without a guard).
  """
  @spec denials() :: non_neg_integer()
  def denials do
    case :persistent_term.get(@guard, nil) do
      {_, counter} -> :counters.get(counter, 1)
      nil -> 0
    end
  end

  @doc false
  def allowed do
    case :persistent_term.get(@guard, nil) do
      {allow, _} -> allow
      nil -> nil
    end
  end

  @doc false
  def denied do
    with {_, counter} <- :persistent_term.get(@guard, nil), do: :counters.add(counter, 1, 1)
    :ok
  end

  # A callback the runtime invokes synchronously (an approval or a compaction
  # summarizer) inherits the fixture of the calling run for the root runs it
  # starts with ExAgent.run/3 or run_stream/3.
  @doc false
  def with_ambient(nil, fun), do: fun.()

  def with_ambient(%__MODULE__{} = f, fun) do
    previous = Process.put(@ambient, f)

    try do
      fun.()
    after
      if previous, do: Process.put(@ambient, previous), else: Process.delete(@ambient)
    end
  end

  @doc false
  def inherit(opts) do
    with false <- Keyword.has_key?(opts, :fixture),
         %__MODULE__{} = f <- Process.get(@ambient),
         true <- valid?(f) do
      Keyword.put(opts, :fixture, f)
    else
      _ -> opts
    end
  end

  @doc """
  Open the cassette at `path`.

  Options:

    * `:mode` — `:replay` (default), `:record` or `:record_missing`. Replay and
      `:record_missing` read the file; `:record` ignores it and replaces it on
      `close/1`. A missing file is `{:error, :fixture_missing}` in replay.
    * `:case` — the UTF-8 string stored in the file as its case name and checked on reading
      (default `Path.basename(path)`). A file of another case is
      `{:error, :invalid_fixture}`.
    * `:tool_stubs` — opt in to strict tool dispatch for this fixture using a
      map of tool names to test callbacks. See `ExAgent.Testing.with_tool_stubs/2`.
    * `:store_requests` — also store each canonical request, after
      `:redact_request`, so a miss reports the JSON Pointer where it differs
      from the nearest recording (default `false`: fingerprints only).
    * `:redact_request` — `(map -> map)` applied to the canonical request before
      its fingerprint, when recording and when replaying.
    * `:redact_response` — `(ExAgent.Message.Response.t() -> ExAgent.Message.Response.t())`
      applied to complete responses before the run sees them. The recorded
      response keeps the model's finish reason. Inherited
      citation excerpts and ranges are cleared before the callback. It may
      return citations with redacted excerpts and ranges for the replacement.
    * `:stream_events` — opt in to capturing stream events. Use `:verbatim`
      to keep normalized model events as delivered, or a unary callback
      that returns a replacement of the same event type or `:drop`.
      This includes text, thinking, tool argument fragments and usage
      snapshots. Tool fragments require the usual preview opt-in. The
      callback runs before the recording run receives the event. If you
      also set `:redact_response`, supply a callback for `:stream_events`.
      By default, recordings contain only terminals. Writes use format v4.
      Replay reads v1 through v4 and uses the stored events when present.

  Other errors: `{:unsupported_fixture_version, v}`, `{:fixture_limit, :bytes}`
  above 32 MiB, `{:fixture_limit, :interactions}` above 1,024 entries per attempt.
  Each captured stream accepts up to 4,096 provisional events before redaction
  and up to 1 MiB of retained event JSON. Exceeding these bounds returns
  `{:fixture_limit, :stream_events}` or `{:fixture_limit, :stream_bytes}`.
  Malformed events and invalid event redactor returns fail the request with
  `:invalid_fixture_stream_event`. An aborted recording keeps the previous file.
  Unknown options or invalid values raise `ArgumentError`.
  """
  @spec open(Path.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def open(path, opts \\ []) do
    Options.validate!(opts, "Fixture.open", [
      :mode,
      :redact_request,
      :redact_response,
      :store_requests,
      :stream_events,
      :tool_stubs,
      :case
    ])

    mode = Keyword.get(opts, :mode, :replay)

    if Keyword.has_key?(opts, :tool_stubs),
      do: ExAgent.Testing.validate!(opts[:tool_stubs], "Fixture.open")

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
    stream_events = opts[:stream_events]

    if Keyword.has_key?(opts, :stream_events) do
      Options.check!(
        is_function(stream_events, 1) or
          (stream_events == :verbatim and not Keyword.has_key?(opts, :redact_response)),
        "Fixture.open",
        :stream_events,
        "a unary redactor, or :verbatim without :redact_response"
      )
    end

    name = Keyword.get(opts, :case, Path.basename(path))

    Options.check!(
      is_binary(name) and String.valid?(name),
      "Fixture.open",
      :case,
      "a UTF-8 string"
    )

    with {:ok, version, attempts} <- load_file(path, mode, name),
         {:ok, pid} <-
           Agent.start_link(fn ->
             %{
               path: path,
               name: name,
               version: version,
               original: attempts,
               remaining: attempts,
               used: %{},
               cursors: %{},
               slots: %{},
               bytes: 0,
               hits: 0,
               recorded: 0,
               misses: 0,
               failures: %{},
               failed: false
             }
           end) do
      {:ok,
       %__MODULE__{
         pid: pid,
         mode: mode,
         store_requests: store,
         stream_events: stream_events,
         tool_stubs: opts[:tool_stubs],
         redact_request: opts[:redact_request],
         redact_response: opts[:redact_response]
       }}
    end
  end

  defp load_file(_, :record, _), do: {:ok, @version, %{}}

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
      {:error, :enoent} when mode == :record_missing -> {:ok, @version, %{}}
      {:error, :enoent} -> {:error, :fixture_missing}
      error -> error
    end
  end

  defp decode(data, name) do
    with {:ok, objects} <- Jason.decode(data, objects: :ordered_objects, strings: :copy),
         {:ok, %{"format" => "exagent.fixture", "version" => v} = doc} <-
           JSON.unique_value(objects) do
      cond do
        v not in [1, 2, @identity_version, @version] ->
          {:error, {:unsupported_fixture_version, v}}

        not Record.exact?(doc, ~w(format version exagent recorded_at case attempts)) or
          not is_binary(doc["exagent"]) or not is_binary(doc["recorded_at"]) or
          doc["case"] != name or not is_list(doc["attempts"]) ->
          {:error, :invalid_fixture}

        true ->
          with {:ok, attempts} <- decode_attempts(doc["attempts"], v),
               do: {:ok, v, attempts}
      end
    else
      _ -> {:error, :invalid_fixture}
    end
  end

  defp decode_attempts(rows, version) do
    Enum.reduce_while(Enum.with_index(rows, 1), {:ok, %{}}, fn {row, i}, {:ok, acc} ->
      with true <- Record.exact?(row, ~w(attempt interactions grading)) and row["attempt"] === i,
           true <- is_list(row["interactions"]) and is_list(row["grading"]),
           count = length(row["interactions"]) + length(row["grading"]),
           true <- count <= @max_entries || {:error, {:fixture_limit, :interactions}},
           :ok <- validate_section(row["interactions"], version),
           :ok <- validate_section(row["grading"], version) do
        {:cont, {:ok, Map.put(acc, i, Map.delete(row, "attempt"))}}
      else
        {:error, _} = error -> {:halt, error}
        _ -> {:halt, {:error, :invalid_fixture}}
      end
    end)
  end

  defp validate_section(entries, version) do
    with :ok <- validate_entries(entries, version) do
      if version >= @identity_version and
           length(Enum.uniq_by(entries, &entry_key/1)) != length(entries),
         do: {:error, :invalid_fixture},
         else: :ok
    end
  end

  defp validate_entries([], _), do: :ok

  defp validate_entries([entry | entries], version) do
    with :ok <- validate_entry(entry, version), do: validate_entries(entries, version)
  end

  defp validate_entry(%{"fingerprint" => fp, "response" => response} = entry, version)
       when is_binary(fp) do
    optional = if version >= 2, do: ~w(request events), else: ~w(request)
    keys = ~w(fingerprint response) ++ Map.keys(Map.take(entry, optional))
    keys = if version >= @identity_version, do: keys ++ ~w(path ordinal), else: keys

    with true <- Record.exact?(entry, keys),
         true <- version < @identity_version or valid_identity?(entry, version),
         true <- not Map.has_key?(entry, "request") or is_map(entry["request"]),
         true <- Regex.match?(~r/\A[a-f0-9]{64}\z/, fp),
         {:ok, [%Response{} = response]} <- Message.from_json(Jason.encode!([response])) do
      validate_events(entry, response)
    else
      _ -> {:error, :invalid_fixture}
    end
  end

  defp validate_entry(_, _), do: {:error, :invalid_fixture}

  defp entry_key(%{"path" => path, "fingerprint" => fp, "ordinal" => ordinal}),
    do: {path, fp, ordinal}

  defp valid_identity?(%{"path" => path, "ordinal" => ordinal}, version),
    do: ordinal in 1..@max_entries and valid_path?(path, version)

  defp valid_path?(["root", label | path], version),
    do: Record.text?(label) and valid_step_path?(path, version)

  defp valid_path?(path, version), do: valid_step_path?(path, version)

  defp valid_step_path?([kind, id, version, step | path], cassette)
       when kind in ["flow", "composition"],
       do: Enum.all?([id, version, step], &Record.text?/1) and valid_child_path?(path, cassette)

  defp valid_step_path?(path, version), do: valid_child_path?(path, version)

  defp valid_child_path?([], _), do: true

  defp valid_child_path?(["child", label | path], @version),
    do: Record.text?(label) and valid_child_path?(path, @version)

  defp valid_child_path?(_, _), do: false

  defp validate_events(%{"events" => events}, response) do
    case StreamEvents.validate_terminal(response) do
      :ok -> StreamEvents.validate(events)
      {:error, _} -> {:error, :invalid_fixture}
    end
  end

  defp validate_events(_, _), do: :ok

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

  # The first replay failure of an attempt's section and how many entries the
  # attempt used there, for Eval's report.
  @doc false
  def status(f, attempt, section \\ "interactions") do
    Agent.get(f.pid, fn s ->
      %{
        failure: Map.get(s.failures, {attempt, section}),
        entries: length(get_in(s.used, [attempt, section]) || [])
      }
    end)
  end

  @doc false
  def entries_by_root(f, attempt) do
    Agent.get(f.pid, fn s ->
      s.used
      |> get_in([attempt, "interactions"])
      |> List.wrap()
      |> Enum.frequencies_by(fn
        %{"path" => ["root", label | _]} -> label
        _ -> nil
      end)
    end)
  end

  @doc """
  Release the fixture. A recording mode writes the file atomically, unless a
  recorded request failed (also when a capability recovered the run) or an
  entry limit was reached (`{:error, :not_written}` or
  `{:error, {:fixture_limit, :bytes}}`; the previous file is kept). Returns
  the counts of replayed (`hits`), newly `recorded` and unmatched (`misses`)
  requests, and the entries `pruned` by `:record_missing`.
  """
  @spec close(t()) :: {:ok, stats()} | {:error, term()}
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
      version: @version,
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
    path = f.path ++ f.child_path
    label = f.label || f.root_label
    path = if label, do: ["root", label | path], else: path
    owner = f.owner || self()
    key = {f.attempt, f.section, path, fp}

    Agent.get_and_update(f.pid, fn s ->
      case Map.get(s.cursors, key, {owner, 0, false}) do
        {^owner, ordinal, false} ->
          identity = %{"path" => path, "fingerprint" => fp, "ordinal" => ordinal + 1}
          lookup_entry(s, f, req, identity, key, owner)

        _ ->
          ambiguous(s, f, fp)
      end
    end)
  end

  defp lookup_entry(s, f, req, identity, key, owner) do
    section = [f.attempt, f.section]
    entries = get_in(s.remaining, section) || []
    original = get_in(s.original, section) || []
    fp = identity["fingerprint"]

    case match_index(s.version, entries, original, identity) do
      :ambiguous ->
        ambiguous(s, f, fp)

      nil when f.mode == :replay ->
        candidates = Enum.filter(original, &(&1["path"] in [nil, identity["path"]]))
        reject(s, f, {:fixture_miss, %{fingerprint: fp, nearest: nearest(req, candidates)}})

      index ->
        case reserve(s, f.attempt, key, owner, identity["ordinal"], is_nil(index)) do
          {:ok, s} when is_nil(index) ->
            {{:record, identity}, %{s | misses: s.misses + 1}}

          {:ok, s} ->
            {entry, rest} = List.pop_at(entries, index)
            entry = Map.merge(entry, identity)
            s = %{s | remaining: put_in(s.remaining, section, rest), hits: s.hits + 1}
            append(s, f, entry, {:ok, entry})

          {:error, reason} ->
            {{:error, reason}, %{s | failed: true}}
        end
    end
  end

  defp match_index(version, entries, _, identity) when version >= @identity_version do
    key = entry_key(identity)
    Enum.find_index(entries, &(entry_key(&1) == key))
  end

  # A legacy entry has no path or ordinal. Duplicate fingerprints are
  # ambiguous even when one of the rows would no longer be available.
  defp match_index(_, entries, original, %{"fingerprint" => fp, "ordinal" => ordinal}) do
    case Enum.count(original, &(&1["fingerprint"] == fp)) do
      0 -> nil
      1 when ordinal == 1 -> Enum.find_index(entries, &(&1["fingerprint"] == fp)) || :ambiguous
      1 -> nil
      _ -> :ambiguous
    end
  end

  defp reserve(s, attempt, key, owner, ordinal, pending?) do
    slots = Map.get(s.slots, attempt, 0)

    if slots < @max_entries do
      {:ok,
       %{
         s
         | slots: Map.put(s.slots, attempt, slots + 1),
           cursors: Map.put(s.cursors, key, {owner, ordinal, pending?})
       }}
    else
      {:error, {:fixture_limit, :interactions}}
    end
  end

  defp ambiguous(s, f, fp), do: reject(s, f, {:fixture_ambiguous, %{fingerprint: fp}})

  defp reject(s, f, reason) do
    failures = Map.put_new(s.failures, {f.attempt, f.section}, reason)

    {{:error, reason},
     %{s | misses: s.misses + 1, failures: failures, failed: s.failed or f.mode != :replay}}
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
    bytes = if f.mode == :replay, do: s.bytes, else: s.bytes + encoded_size(e)

    if bytes > @limit do
      {{:error, {:fixture_limit, :bytes}}, %{s | failed: true}}
    else
      row = Map.update!(row, f.section, &(&1 ++ [e]))
      {reply, %{s | used: Map.put(s.used, f.attempt, row), bytes: bytes}}
    end
  end

  defp encoded_size(entry), do: IO.iodata_length(Jason.encode_to_iodata!(entry))

  @doc false
  def save_entry(f, e) do
    {path, fp, ordinal} = entry_key(e)
    key = {f.attempt, f.section, path, fp}

    Agent.get_and_update(f.pid, fn s ->
      {owner, ^ordinal, true} = s.cursors[key]
      s = put_in(s.cursors[key], {owner, ordinal, false})
      append(%{s | recorded: s.recorded + 1}, f, e, :ok)
    end)
  end
end
