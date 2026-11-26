defmodule ExAgent.Eval.Fixtures do
  @moduledoc false
  alias ExAgent.{Fixture, Options, RequestError}
  alias ExAgent.Eval.{Report, Result}

  @miss_diagnostic %{type: "fixture_miss", provider: "fixture"}
  @wire_miss %{"type" => "fixture_miss", "provider" => "fixture"}

  def miss_diagnostic, do: @miss_diagnostic

  def miss_message,
    do: "fixture_miss (no recorded model request matched). Run mix exagent.eval --record-missing."

  def miss?(%Result{error: error, scores: scores}),
    do: miss?(error) or Enum.any?(scores, &miss?(&1[:diagnostic]))

  def miss?({:model_request_failed, %RequestError{provider: :fixture, reason: reason}}),
    do: miss?(reason)

  def miss?({:fixture_miss, _}), do: true
  def miss?(diagnostic) when diagnostic in [@miss_diagnostic, @wire_miss], do: true
  def miss?(_), do: false

  def path(dir, name) do
    slug = name |> String.replace(~r/[^A-Za-z0-9_-]+/, "-") |> String.slice(0, 80)
    hash = :crypto.hash(:sha256, name) |> Base.encode16(case: :lower) |> binary_part(0, 8)
    Path.join(dir, slug <> "-" <> hash <> ".json")
  end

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
      Map.new(cases, fn c ->
        {c.name,
         Fixture.open(
           path(opts[:dir], c.name),
           Keyword.put(Keyword.delete(opts, :dir), :case, c.name)
         )}
      end)

    try do
      fun.(fixtures)
    after
      for {_, {:ok, f}} <- fixtures, Process.alive?(f.pid), do: Agent.stop(f.pid)
    end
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
      # The first replay miss explains what followed it in the attempt, also
      # when a tool, advisor or summarizer absorbed it.
      failure ->
        %{r | error: fixture_error(failure), passed: false}

      is_integer(r.requests) and r.requests > entries and (is_nil(r.error) or entries == 0) ->
        if f.mode != :replay, do: Fixture.abort(f)
        %{r | error: fixture_error(:fixture_bypassed), passed: false}

      true ->
        r
    end
  end

  defp fixture_error(reason),
    do: {:model_request_failed, %RequestError{provider: :fixture, reason: reason}}
end
