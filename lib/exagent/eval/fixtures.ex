defmodule ExAgent.Eval.Fixtures do
  @moduledoc false
  alias ExAgent.{Fixture, Options}
  alias ExAgent.Eval.Report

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
      [:dir, :mode, :store_requests, :redact_request, :redact_response],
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

  def finish(report, fixtures) when map_size(fixtures) == 0, do: report

  def finish(report, fixtures) do
    statuses =
      Map.new(fixtures, fn
        {name, {:ok, f}} ->
          if f.mode != :replay and
               Enum.any?(
                 report.results,
                 &(&1.case == name and
                     (&1.error != nil or Enum.any?(&1.scores, fn score -> score[:error] end)))
               ),
             do: Fixture.abort(f)

          {name, {f.mode, Fixture.close(f)}}

        {name, error} ->
          {name, {:replay, error}}
      end)

    Enum.map(report.results, fn r ->
      case statuses[r.case] do
        {mode, {:ok, _}} ->
          %{r | fixture: mode}

        {:replay, _} ->
          %{r | fixture: :replay}

        {_, {:error, reason}} ->
          %{r | fixture: :not_written, error: r.error || reason, passed: false}
      end
    end)
    |> Report.new()
  end
end
