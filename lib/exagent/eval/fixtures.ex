defmodule ExAgent.Eval.Fixtures do
  @moduledoc false
  alias ExAgent.{Fixture, Options, RequestError}
  alias ExAgent.Eval.{Capture, Case, Report, Result}

  @replay_errors [:fixture_miss, :fixture_ambiguous]
  @replay_types Enum.map(@replay_errors, &Atom.to_string/1)
  @simulator_root "exagent.eval.simulator/"

  def message(%{type: "fixture_miss"}),
    do:
      "fixture_miss (no recorded model request matched). " <>
        "Use mix exagent.eval --record-missing for gaps or --record with a fresh " <>
        "--fixtures directory for full scripts. Recording can call providers."

  def message(%{type: "fixture_ambiguous"}),
    do:
      "fixture_ambiguous (equal requests lack a unique recording). " <>
        "Label independent roots and re-record with mix exagent.eval --record."

  def diagnostic(%Result{error: error, scores: scores}),
    do: diagnostic(error) || Enum.find_value(scores, &diagnostic(&1[:diagnostic]))

  def diagnostic({:model_request_failed, %RequestError{provider: :fixture, reason: reason}}),
    do: diagnostic(reason)

  def diagnostic({reason, _}) when reason in @replay_errors,
    do: %{type: Atom.to_string(reason), provider: "fixture"}

  def diagnostic(%{type: type, provider: "fixture"} = value)
      when type in @replay_types and map_size(value) == 2,
      do: value

  def diagnostic(%{"type" => type, "provider" => "fixture"} = value)
      when type in @replay_types and map_size(value) == 2,
      do: %{type: type, provider: "fixture"}

  def diagnostic(_), do: nil

  def path(dir, %Case{} = entry) do
    if Capture.captured?(entry), do: Capture.fixture_path(dir, entry), else: path(dir, entry.name)
  end

  def path(dir, name) do
    slug = name |> String.replace(~r/[^A-Za-z0-9_-]+/, "-") |> String.slice(0, 80)
    hash = :crypto.hash(:sha256, name) |> Base.encode16(case: :lower) |> binary_part(0, 8)
    Path.join(dir, slug <> "-" <> hash <> ".json")
  end

  def simulator_view(nil, _), do: nil

  def simulator_view(fixture, turn),
    do: Fixture.with_label(fixture, @simulator_root <> to_string(turn))

  def simulated_target_view(nil, _), do: nil

  def simulated_target_view(fixture, turn),
    do: Fixture.with_label(fixture, "exagent.eval.target/#{turn}")

  def with_cases(_, nil, fun), do: fun.(%{})

  def with_cases(cases, opts, fun) do
    Options.validate!(
      opts,
      "Eval fixtures",
      [
        :dir,
        :mode,
        :store_requests,
        :redact_request,
        :redact_response,
        :stream_events,
        :tool_stubs
      ],
      [:dir]
    )

    Options.check!(is_binary(opts[:dir]), "Eval fixtures", :dir, "a directory")

    fixtures =
      Map.new(cases, fn entry -> {entry.name, open(entry, opts)} end)

    try do
      fun.(fixtures)
    after
      for {_, {:ok, f}} <- fixtures, Process.alive?(f.pid), do: Agent.stop(f.pid)
    end
  end

  defp open(entry, opts) do
    {dir, opts} = Keyword.pop!(opts, :dir)

    opts =
      if Capture.captured?(entry) do
        [tool_stubs: Capture.tool_stubs(entry)]
      else
        opts
      end

    Fixture.open(path(dir, entry), Keyword.put(opts, :case, entry.name))
  end

  def for_attempt(fixtures, name, i) do
    case fixtures[name] do
      nil -> {:ok, nil}
      {:ok, f} -> Fixture.attempt(f, i)
      error -> error
    end
  end

  def finish(report, fixtures, _opts) when map_size(fixtures) == 0, do: report

  # A deterministic run or grading failure is recorded like any other outcome.
  # A case is not written when a recorded request failed, an attempt or its
  # scoring did not finish (aborted by Eval), an entry limit was reached, or a
  # run admitted model requests that never reached the fixture.
  def finish(report, fixtures, opts) do
    results =
      Enum.map(report.results, fn r ->
        case fixtures[r.case] do
          {:ok, f} -> fixture_outcome(r, f)
          _ -> r
        end
      end)

    statuses =
      Map.new(fixtures, fn
        {name, {:ok, f}} -> {name, {f.mode, Fixture.close(f)}}
        {name, error} -> {name, {Keyword.get(opts, :mode, :replay), error}}
      end)

    Enum.map(results, fn r ->
      case statuses[r.case] do
        {mode, {:ok, _}} ->
          %{r | fixture: mode}

        # An unreadable cassette: its attempts already failed with the reason.
        {:replay, {:error, _}} ->
          %{r | fixture: :replay}

        {_, {:error, reason}} ->
          %{r | fixture: :not_written, error: r.error || reason, passed: false}
      end
    end)
    |> Report.new()
  end

  defp fixture_outcome(r, f) do
    %{failure: failure, entries: entries} = Fixture.status(f, r.attempt)

    cond do
      # The first failed match explains what followed it in the attempt, also
      # when a tool, advisor or summarizer absorbed it.
      failure ->
        %{r | error: fixture_error(failure), passed: false}

      bypassed?(r, f, entries) ->
        if f.mode != :replay, do: Fixture.abort(f)
        %{r | error: fixture_error(:fixture_bypassed), passed: false}

      true ->
        r
    end
  end

  defp bypassed?(%{simulation: nil} = r, _fixture, entries),
    do: missing_entries?(r.requests, entries, r.error)

  defp bypassed?(r, fixture, entries) do
    simulator_entries =
      for {label, count} <- Fixture.entries_by_root(fixture, r.attempt),
          is_binary(label) and String.starts_with?(label, @simulator_root),
          reduce: 0,
          do: (total -> total + count)

    missing_entries?(r.requests, entries - simulator_entries, r.error) or
      missing_entries?(get_in(r.simulation, [:usage, :requests]), simulator_entries, r.error)
  end

  defp missing_entries?(requests, entries, error),
    do: is_integer(requests) and requests > entries and (is_nil(error) or entries == 0)

  defp fixture_error(reason),
    do: {:model_request_failed, %RequestError{provider: :fixture, reason: reason}}
end
