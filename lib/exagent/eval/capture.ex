defmodule ExAgent.Eval.Capture do
  @moduledoc stability: :candidate
  @moduledoc """
  Export a settled C7 agent turn as a redacted Eval case and an offline cassette.

  **Stability — Candidate.**
  """

  alias ExAgent.{Fixture, Guardrail, Options, RunError}
  alias ExAgent.Continuation.Record
  alias ExAgent.Eval.{Case, Fixtures, Scenario}
  alias ExAgent.Eval.Capture.{Journal, Replay}

  @case_options [:name, :redact, :input, :expected, :version]
  @options @case_options ++ [:suite, :dir, :run_opts]
  @required [:name, :suite, :redact]
  @default_dir "evals/fixtures"
  @case_bytes 8 * 1024 * 1024

  @type field ::
          :input
          | :expected
          | :output
          | :model_text
          | :tool_name
          | :tool_arguments
          | :tool_result
          | :denial_message
  @type redactor :: (field(), term() -> {:ok, term()} | :drop)

  @doc validated_options: {@options, @required}
  @doc """
  Capture a trusted diagnostic read from `ExAgent.Continuation.get/3` with
  `diagnostics: true`. The host authorizes the exact Store scope and run before
  supplying the read. Supply the suite's test agent and the same `:run_opts`
  it uses in CI, for example to apply its permissions and synthetic dependencies.
  Capture uses an isolated ETS Store, a scripted `Models.Test` and strict
  tool substitutes. It runs the test agent's application hooks and validators.

  Required options are the non-secret identifiers `:suite` and `:name`, and
  a `:redact` function of arity two. It must supply safe replacements for
  model text, tool names and arguments, replayable tool results and any
  custom denial message. The `:input`, `:expected`, `:output` redaction
  fields and options follow `ExAgent.Eval.Case.from_run/2`. Supply a text
  prompt, either redacted from the journal or with `:input`. The host can
  supply a synthetic history prefix through `:run_opts`. Reasoning, citations,
  provider references, raw requests and review actor identities are omitted.

  The case and cassette are published together under `:dir` (default
  `"evals/fixtures"`). An existing capture with the same suite and case name
  is kept. Replay uses `mix exagent.eval --suite NAME`.
  The source can include root approval pauses and failed turns with retained
  evidence. Set `:retain_failed_turn` in the source continuation configuration
  to retain failed turn bodies for authorized diagnostics. An output guardrail
  failure requires a test guardrail that reproduces the stored verdict. Fatal
  tool errors use a synthetic cause and retain any qualified usage.

  A missing body returns `{:error, {:capture_body_unavailable, body, cause}}`.
  Supply a synthetic `:input` when only the prompt is missing. For a purged,
  withheld or never-retained model reply or tool result, write a synthetic
  fixture. Capture rejects deferral resolutions, workflows and unsettled
  effects. Grading belongs to the suite's replay.
  """
  @spec from_run(ExAgent.Continuation.run_details(), ExAgent.t(), keyword()) ::
          {:ok, %{case: Path.t(), fixture: Path.t()}} | {:error, term()}
  def from_run(details, %ExAgent{} = agent, opts) do
    label = "Eval.Capture.from_run"
    opts = Options.validate!(opts, label, @options, @required)
    suite = opts[:suite]
    root = Keyword.get(opts, :dir, @default_dir)
    run_opts = Keyword.get(opts, :run_opts, [])
    Options.check!(Record.text?(suite), label, :suite, "1 to 512 UTF-8 bytes")
    Options.check!(is_binary(root) and root != "", label, :dir, "a directory path")
    ExAgent.run_options!(run_opts)

    with {:ok, entry} <- capture_case(details, Keyword.take(opts, @case_options)),
         :ok <- target(agent),
         {:ok, script, capture, verdict} <- Journal.project(details, opts[:redact]),
         capture = Map.put(capture, "suite", suite),
         true <- Replay.valid?(entry.input, capture) or {:error, :unsupported_capture},
         entry = %{entry | metadata: Map.put(entry.metadata, :capture, capture)},
         {:ok, data} <- Case.to_map(entry),
         {:ok, bytes} <- Jason.encode(data),
         true <- byte_size(bytes) <= @case_bytes or {:error, :capture_case_limit} do
      dir = bundle(root, suite, entry.name)
      save(dir, bytes, fn path -> record(path, agent, entry, run_opts, script, verdict) end)
    end
  end

  defp capture_case(details, opts) do
    case Case.from_run(details, opts) do
      {:error, :missing_input} = error ->
        if Keyword.has_key?(opts, :input) or not is_nil(Case.retained_c7_prompt(details)) do
          error
        else
          with {:ok, prompt} <- Journal.prompt(details),
               do: Case.from_run(details, Keyword.put(opts, :input, prompt))
        end

      result ->
        result
    end
  end

  @doc false
  def captured?(%Case{metadata: %{source: :continuation, capture: _}}), do: true
  def captured?(_), do: false

  @doc false
  def cases!(root, suite, only) do
    paths =
      if only do
        path = bundle(root, suite, only)
        if File.exists?(path), do: [path], else: []
      else
        base = bundle_root(root, suite)

        case File.ls(base) do
          {:ok, entries} ->
            for name <- Enum.sort(entries),
                not String.starts_with?(name, "."),
                do: Path.join(base, name)

          {:error, :enoent} ->
            []

          {:error, _} ->
            raise ArgumentError, "cannot list captured evaluation cases"
        end
      end

    Enum.map(paths, &load_case!(&1, root, suite))
  end

  defp load_case!(path, root, suite) do
    with {:ok, bytes} <- read_case(Path.join(path, "case.json")),
         {:ok, data} <- ExAgent.Tool.JSON.decode_unique(bytes),
         {:ok, %Case{metadata: %{source: :continuation, capture: capture}} = entry} <-
           Case.from_map(data),
         true <- Record.text?(entry.name) and Replay.valid?(entry.input, capture),
         true <- capture["suite"] == suite and bundle(root, suite, entry.name) == path do
      entry
    else
      _ -> raise ArgumentError, "invalid captured evaluation case in #{path}"
    end
  end

  defp read_case(path) do
    with {:ok, io} <- File.open(path, [:read, :binary]) do
      try do
        case IO.binread(io, @case_bytes + 1) do
          bytes when is_binary(bytes) and byte_size(bytes) <= @case_bytes -> {:ok, bytes}
          _ -> {:error, :invalid_capture_case}
        end
      after
        File.close(io)
      end
    end
  end

  @doc false
  def fixture_path(root, %Case{name: name, metadata: %{capture: %{"suite" => suite}}}),
    do: Path.join(bundle(root, suite, name), "fixture.json")

  @doc false
  def tool_stubs(%Case{metadata: %{capture: capture}}), do: Replay.tool_stubs(capture)

  @doc false
  def validate_replay!(entry, agent, fixtures) do
    if captured?(entry) do
      unless is_list(fixtures) and Keyword.get(fixtures, :mode, :replay) == :replay,
        do: raise(ArgumentError, "captured cases require fixture replay")

      unless target(agent) == :ok,
        do: raise(ArgumentError, "captured cases require an ExAgent target without handoffs")

      unless Replay.valid?(entry.input, entry.metadata.capture),
        do: raise(ArgumentError, "invalid captured evaluation case")
    end
  end

  @doc false
  def replay(agent, entry, opts, play), do: Replay.play(agent, entry, opts, [:invalid], play)

  defp target(%ExAgent{handoffs: []}), do: :ok
  defp target(_), do: {:error, {:unsupported, :capture_target}}

  defp bundle(root, suite, name), do: slug_path(bundle_root(root, suite), name)
  defp bundle_root(root, suite), do: slug_path(Path.join(root, "captured"), suite)
  defp slug_path(root, name), do: root |> Fixtures.path(name) |> Path.rootname(".json")

  defp save(dir, bytes, record) do
    parent = Path.dirname(dir)

    with :ok <- File.mkdir_p(parent),
         {:error, :enoent} <- File.lstat(dir),
         temp = Path.join(parent, "." <> ExAgent.Run.new_id("capture")),
         :ok <- File.mkdir(temp) do
      try do
        with :ok <- File.chmod(temp, 0o700),
             :ok <- record.(Path.join(temp, "fixture.json")),
             :ok <- File.write(Path.join(temp, "case.json"), bytes, [:exclusive]),
             :ok <- publish(temp, dir) do
          {:ok, %{case: Path.join(dir, "case.json"), fixture: Path.join(dir, "fixture.json")}}
        end
      after
        File.rm_rf(temp)
      end
    else
      {:ok, _} -> {:error, :capture_exists}
      {:error, _} = error -> error
    end
  end

  defp publish(temp, dir) do
    case File.rename(temp, dir) do
      {:error, reason} when reason in [:eexist, :enotempty] -> {:error, :capture_exists}
      outcome -> outcome
    end
  end

  defp record(path, agent, entry, opts, script, verdict) do
    with {:ok, fixture} <-
           Fixture.open(path, mode: :record, case: entry.name, tool_stubs: tool_stubs(entry)) do
      try do
        play = &Scenario.run(&1, &2, &3, fn _ -> :ok end)
        outcome = Replay.play(agent, entry, Keyword.put(opts, :fixture, fixture), script, play)

        capture = entry.metadata.capture
        requests = capture["requests"]

        with {:scenario, [_], result, error, nil} <- outcome,
             true <- Replay.complete?(result, capture) and recordable?(verdict, result, error),
             {:ok, %{recorded: ^requests}} <- Fixture.close(fixture) do
          :ok
        else
          _ -> {:error, :capture_harness_mismatch}
        end
      after
        if Process.alive?(fixture.pid) do
          Fixture.abort(fixture)
          Fixture.close(fixture)
        end
      end
    end
  rescue
    _ -> {:error, :capture_harness_mismatch}
  catch
    _, _ -> {:error, :capture_harness_mismatch}
  end

  defp recordable?(nil, _result, error), do: is_nil(error)
  defp recordable?(verdict, %{status: :failed}, error), do: matches_verdict?(verdict, error)
  defp recordable?(_, _, _), do: false

  defp matches_verdict?(:failed, error), do: not is_nil(error)

  defp matches_verdict?(
         {:guardrail, {:capability_failed, Guardrail, stage, :guardrail_check_failed}},
         {:capability_failed, Guardrail, stage, _}
       ),
       do: true

  defp matches_verdict?({:guardrail, expected}, error), do: expected === error

  defp matches_verdict?(:tool_failure, {:tool_execution_failed, _, :captured_tool_failure}),
    do: true

  defp matches_verdict?(:tool_failure, {:tool_execution_failed, _, %RunError{} = error}),
    do: error.reason == :captured_tool_failure

  defp matches_verdict?(_, _), do: false
end
