defmodule ExAgent.Eval.ReportJSON do
  @moduledoc false
  alias ExAgent.Eval.{Fixtures, Report, Result}
  alias ExAgent.Continuation.Record
  @top ~w(format version exagent created_at suite mode evaluators cases results warnings)
  @versions [1, 2, 3, 4]
  @reliability_fields ~w(reliability case_reliability)
  @fields ~w(case attempt fixture run_status continuation_id error duration_ms input_tokens output_tokens requests tool_calls cost_cents known_cost_cents token_coverage grading scores passed)
  @grading ~w(input_tokens output_tokens token_coverage requests request_coverage cost_cents known_cost_cents)
  @grading_keys Map.new(@grading, &{&1, String.to_atom(&1)})
  # The reader maps every key and enumerated value explicitly: a fresh VM has
  # not necessarily loaded the modules that define these atoms
  # (String.to_existing_atom/1 would reject a valid report).
  @result_keys Map.new(["incomplete_turn", "turn_count" | @fields], &{&1, String.to_atom(&1)})
  @score_fields ~w(name score passed reason error)
  @score_keys Map.new(["diagnostic" | @score_fields], &{&1, String.to_atom(&1)})
  @case_keys %{"name" => :name, "digest" => :digest, "verified" => :verified}
  @evaluator_keys %{"name" => :name, "threshold" => :threshold, "version" => :version}
  @coverage_keys %{"input" => :input, "output" => :output}
  @coverage_values %{"complete" => :complete, "partial" => :partial, "unknown" => :unknown}
  @modes %{"live" => :live, "record" => :record, "replay" => :replay}
  @fixtures %{
    "replay" => :replay,
    "record" => :record,
    "record_missing" => :record_missing,
    "not_written" => :not_written
  }
  @run_statuses Map.new(
                  ~w(succeeded paused failed running cancelled),
                  &{&1, String.to_atom(&1)}
                )
  @simulation_stops Map.new(
                      ~w(condition_met max_turns paused failed interrupted),
                      &{&1, String.to_atom(&1)}
                    )
  @max_reason 2048
  def to_map(report, opts \\ []) do
    opts =
      ExAgent.Options.validate!(opts, "Report.to_map", [
        :version,
        include_content: false,
        output_preview: 1024,
        reasons: true
      ])

    version = Keyword.get(opts, :version, 4)
    ExAgent.Options.check!(version in @versions, "Report.to_map", :version, "1, 2, 3 or 4")
    include_content = opts[:include_content]
    preview_limit = opts[:output_preview]
    reasons = opts[:reasons]

    ExAgent.Options.check!(
      is_boolean(include_content),
      "Report.to_map",
      :include_content,
      "a boolean"
    )

    ExAgent.Options.check!(
      is_integer(preview_limit) and preview_limit in 0..1024,
      "Report.to_map",
      :output_preview,
      "0 to 1024 bytes"
    )

    ExAgent.Options.check!(is_boolean(reasons), "Report.to_map", :reasons, "a boolean")

    max = if include_content, do: preview_limit, else: 0
    reasons = include_content and reasons

    rows =
      for r <- report.results do
        row = r |> Map.from_struct() |> Map.delete(:output)
        row = if version < 4 or is_nil(r.simulation), do: Map.delete(row, :simulation), else: row

        row =
          if version == 1 and r.incomplete_turn,
            do: %{row | requests: nil, tool_calls: nil},
            else: row

        row =
          if version == 1 or is_nil(r.turn_count),
            do: Map.drop(row, [:turn_count, :incomplete_turn]),
            else: row

        row = %{
          row
          | error: if(report.imported, do: r.error, else: diagnostic(r.error)),
            scores: Enum.map(r.scores, &encode_score(&1, reasons, version))
        }

        if max == 0, do: row, else: Map.put(row, :output_preview, preview(r.output, max))
      end

    doc = %{
      format: "exagent.eval_report",
      version: version,
      exagent: to_string(Application.spec(:exagent, :vsn)),
      created_at: report.created_at,
      suite: report.suite,
      mode: if(report.mode == :record_missing, do: :record, else: report.mode),
      evaluators: encode_evaluators(report.evaluators, version),
      cases: encode_cases(report.cases, version),
      results: rows,
      warnings:
        for(
          {:judge_same_model, name} <- Map.get(report.summary, :warnings, []),
          do: %{type: "judge_same_model", evaluator: name}
        )
    }

    doc = if version == 4, do: Map.merge(doc, encode_reliability(report.summary)), else: doc
    portable_map(doc)
  end

  defp encode_reliability(summary) do
    %{
      "reliability" => encode_metrics(summary.reliability),
      "case_reliability" =>
        Map.new(summary.case_reliability, fn {name, m} -> {name, encode_metrics(m)} end)
    }
  end

  defp encode_metrics(metrics) do
    Map.new(metrics, fn {k, %{pass_at_k: any, pass_all_k: all}} ->
      {Integer.to_string(k), %{"pass_at_k" => any, "pass_all_k" => all}}
    end)
  end

  defp encode_evaluators(evaluators, version) when version >= 3, do: evaluators

  defp encode_evaluators(evaluators, _version),
    do: evaluators |> Enum.map(&Map.delete(&1, :version)) |> Enum.uniq_by(& &1.name)

  defp encode_cases(cases, version) when version >= 3, do: cases
  defp encode_cases(cases, _version), do: Enum.map(cases, &Map.delete(&1, :verified))

  defp encode_score(score, reasons, version) do
    score = if version >= 3, do: score, else: Map.delete(score, :diagnostic)

    score
    |> Map.delete(:fixture_error)
    |> Map.put_new(:error, false)
    |> Map.update!(:reason, &if(reasons, do: preview(&1, @max_reason)))
  end

  defp portable_map(doc) do
    with {:ok, json} <- Jason.encode(doc, maps: :strict),
         {:ok, map} <- Jason.decode(json),
         true <- valid_document?(map, map["version"]),
         :ok <- unique_attempts(map["results"]) do
      {:ok, map}
    else
      _ -> {:error, :invalid_report}
    end
  catch
    _, _ -> {:error, :invalid_report}
  end

  defp diagnostic(nil), do: nil

  defp diagnostic(error) do
    Fixtures.diagnostic(error) || ExAgent.ErrorProjection.diagnostic(error)
  end

  defp preview(nil, _), do: nil

  defp preview(term, max) do
    str = if is_binary(term), do: term, else: inspect(term, printable_limit: max)
    bytes = binary_part(str, 0, min(byte_size(str), max))

    case :unicode.characters_to_binary(bytes) do
      s when is_binary(s) -> s
      {_, prefix, _} -> prefix
    end
  end

  def from_map(%{"format" => "exagent.eval_report", "version" => v}) when v not in @versions,
    do: {:error, {:unsupported_report_version, v}}

  def from_map(%{"format" => "exagent.eval_report", "version" => version} = doc) do
    with true <- valid_document?(doc, version),
         :ok <- unique_attempts(doc["results"]),
         report = doc["results"] |> Enum.map(&decode_result/1) |> Report.new(),
         true <-
           version < 4 or Map.take(doc, @reliability_fields) == encode_reliability(report.summary) do
      warnings = for w <- doc["warnings"], do: {:judge_same_model, w["evaluator"]}
      report = put_in(report.summary.warnings, warnings)

      {:ok,
       %{
         report
         | suite: doc["suite"],
           imported: true,
           mode:
             if(
               doc["mode"] == "record" and
                 Enum.any?(report.results, &(&1.fixture == :record_missing)),
               do: :record_missing,
               else: value(@modes, doc["mode"])
             ),
           created_at: doc["created_at"],
           cases: Enum.map(doc["cases"], &Map.put_new(keys(&1, @case_keys), :verified, false)),
           evaluators:
             Enum.map(doc["evaluators"], &Map.put_new(keys(&1, @evaluator_keys), :version, nil))
       }}
    else
      false -> {:error, :invalid_report}
      {:error, _} = error -> error
    end
  end

  def from_map(_), do: {:error, :invalid_report}

  defp valid_document?(doc, version) do
    keys = if version == 4, do: @top ++ @reliability_fields, else: @top

    Record.exact?(doc, keys) and is_binary(doc["exagent"]) and nullable_text?(doc["suite"]) and
      nullable_text?(doc["created_at"]) and
      (version < 4 or Enum.all?(@reliability_fields, &is_map(doc[&1]))) and
      (is_nil(doc["mode"]) or Map.has_key?(@modes, doc["mode"])) and
      evaluators?(doc["evaluators"], version) and
      unique_rows?(doc["cases"], &case?(&1, version)) and
      is_list(doc["results"]) and Enum.all?(doc["results"], &result?(&1, version)) and
      is_list(doc["warnings"]) and Enum.all?(doc["warnings"], &warning?/1)
  end

  defp value(_values, nil), do: nil
  defp value(values, s), do: Map.fetch!(values, s)
  defp keys(map, known), do: Map.new(map, fn {k, v} -> {Map.fetch!(known, k), v} end)

  defp decode_result(row) do
    coverage = decode_coverage(row["token_coverage"])

    scores =
      for s <- row["scores"] do
        score = keys(if(s["error"], do: s, else: Map.delete(s, "error")), @score_keys)

        if Map.has_key?(score, :diagnostic),
          do: %{score | diagnostic: Fixtures.diagnostic(score.diagnostic)},
          else: score
      end

    attrs = row |> Map.drop(["output_preview", "simulation"]) |> keys(@result_keys)

    struct!(
      Result,
      Map.merge(attrs, %{
        fixture: value(@fixtures, row["fixture"]),
        run_status: value(@run_statuses, row["run_status"]),
        output: row["output_preview"],
        scores: scores,
        passed: Result.passed?(row["error"], scores),
        token_coverage: coverage,
        grading: decode_grading(row["grading"]),
        simulation: decode_simulation(row["simulation"])
      })
    )
  end

  defp decode_simulation(nil), do: nil

  defp decode_simulation(%{"stop" => stop, "usage" => usage}),
    do: %{stop: value(@simulation_stops, stop), usage: decode_grading(usage)}

  defp decode_grading(nil), do: nil

  defp decode_grading(grading) do
    grading
    |> keys(@grading_keys)
    |> Map.update!(:token_coverage, &decode_coverage/1)
    |> Map.update!(:request_coverage, &value(@coverage_values, &1))
  end

  defp decode_coverage(coverage),
    do:
      Map.new(coverage, fn {k, v} ->
        {Map.fetch!(@coverage_keys, k), value(@coverage_values, v)}
      end)

  defp unique_rows?(rows, fun),
    do: is_list(rows) and Enum.all?(rows, fun) and Enum.uniq_by(rows, & &1["name"]) == rows

  defp unique_attempts(rows) do
    Enum.reduce_while(rows, MapSet.new(), fn row, seen ->
      key = {row["case"], row["attempt"]}

      if MapSet.member?(seen, key),
        do: {:halt, {:error, {:duplicate_attempt, key}}},
        else: {:cont, MapSet.put(seen, key)}
    end)
    |> case do
      %MapSet{} -> :ok
      error -> error
    end
  end

  defp evaluators?(rows, version) when version >= 3,
    do: is_list(rows) and Enum.all?(rows, &evaluator?(&1, version)) and Enum.uniq(rows) == rows

  defp evaluators?(rows, version), do: unique_rows?(rows, &evaluator?(&1, version))

  defp evaluator?(%{"version" => version} = m, format) when format >= 3,
    do: (is_nil(version) or Record.text?(version)) and evaluator?(Map.delete(m, "version"), 2)

  defp evaluator?(m, version) when version in [1, 2],
    do: Record.exact?(m, ~w(name threshold)) and is_binary(m["name"]) and rate?(m["threshold"])

  defp evaluator?(_, _), do: false

  defp case?(%{"verified" => verified} = m, version) when version >= 3,
    do: is_boolean(verified) and case?(Map.delete(m, "verified"), 2)

  defp case?(m, version) when version in [1, 2],
    do:
      Record.exact?(m, ~w(name digest)) and is_binary(m["name"]) and is_binary(m["digest"]) and
        Regex.match?(~r/\A[a-f0-9]{64}\z/, m["digest"])

  defp case?(_, _), do: false

  defp rate?(n), do: is_number(n) and n >= 0 and n <= 1
  defp nullable_text?(s), do: is_nil(s) or is_binary(s)

  defp result?(r, version) do
    is_map(r) and row_fields?(Map.delete(r, "output_preview"), version) and
      is_binary(r["case"]) and Record.positive?(r["attempt"]) and is_boolean(r["passed"]) and
      (is_nil(r["fixture"]) or Map.has_key?(@fixtures, r["fixture"])) and
      (is_nil(r["run_status"]) or Map.has_key?(@run_statuses, r["run_status"])) and
      nullable_text?(r["continuation_id"]) and
      nullable_text?(r["output_preview"]) and byte_size(r["output_preview"] || "") <= 1024 and
      diagnostic?(r["error"]) and
      Enum.all?(
        ~w(requests tool_calls duration_ms input_tokens output_tokens),
        &(is_nil(r[&1]) or Record.counter?(r[&1]))
      ) and
      Enum.all?(
        ~w(cost_cents known_cost_cents),
        &(is_nil(r[&1]) or (is_number(r[&1]) and r[&1] >= 0))
      ) and
      coverage?(r["token_coverage"]) and (is_nil(r["grading"]) or grading?(r["grading"])) and
      is_list(r["scores"]) and Enum.all?(r["scores"], &score?(&1, version))
  end

  defp row_fields?(%{"simulation" => %{"stop" => stop, "usage" => usage} = sim} = row, 4) do
    Record.exact?(sim, ~w(stop usage)) and Map.has_key?(@simulation_stops, stop) and
      (is_nil(usage) or grading?(usage)) and row_fields?(Map.delete(row, "simulation"), 4)
  end

  defp row_fields?(%{"turn_count" => turns, "incomplete_turn" => incomplete} = row, version)
       when version >= 2,
       do:
         Record.positive?(turns) and is_boolean(incomplete) and
           (not incomplete or not is_nil(row["error"])) and
           Record.exact?(Map.drop(row, ["turn_count", "incomplete_turn"]), @fields)

  # Accept turn counts emitted by the pre-release v1 writer.
  defp row_fields?(%{"turn_count" => turns} = row, 1),
    do: Record.positive?(turns) and Record.exact?(Map.delete(row, "turn_count"), @fields)

  defp row_fields?(row, _version), do: Record.exact?(row, @fields)

  defp coverage?(c),
    do:
      Record.exact?(c, ~w(input output)) and
        Enum.all?(Map.values(c), &Map.has_key?(@coverage_values, &1))

  defp grading?(g) do
    Record.exact?(g, @grading) and coverage?(g["token_coverage"]) and
      Map.has_key?(@coverage_values, g["request_coverage"]) and
      Enum.all?(~w(input_tokens output_tokens requests), &Record.counter?(g[&1])) and
      Enum.all?(
        ~w(cost_cents known_cost_cents),
        &(is_nil(g[&1]) or (is_number(g[&1]) and g[&1] >= 0))
      )
  end

  defp warning?(w),
    do:
      Record.exact?(w, ~w(type evaluator)) and w["type"] == "judge_same_model" and
        is_binary(w["evaluator"])

  defp diagnostic?(nil), do: true

  defp diagnostic?(%{"type" => t} = d),
    do: is_binary(t) and Map.keys(d) -- ~w(type provider status) == []

  defp diagnostic?(_), do: false

  defp score?(s, version) when version >= 3 and is_map_key(s, "diagnostic") do
    s["error"] == true and s["score"] == 0 and s["passed"] == false and
      not is_nil(Fixtures.diagnostic(s["diagnostic"])) and
      score?(Map.delete(s, "diagnostic"), version)
  end

  defp score?(s, _version),
    do:
      Record.exact?(s, @score_fields) and is_binary(s["name"]) and
        (is_nil(s["score"]) or rate?(s["score"])) and s["passed"] in [true, false, nil] and
        is_boolean(s["error"]) and nullable_text?(s["reason"])
end
