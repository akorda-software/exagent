defmodule ExAgent.Eval.ReportJSON do
  @moduledoc false
  alias ExAgent.Eval.{Fixtures, Report, Result}
  alias ExAgent.Continuation.Record
  @version 1
  @reliability_fields ~w(reliability case_reliability)
  @top ~w(format version exagent created_at suite mode evaluators cases results warnings) ++
         @reliability_fields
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
      ExAgent.Options.validate!(opts, "Report.to_map",
        include_content: false,
        output_preview: 1024,
        reasons: true
      )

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
        row = if is_nil(r.simulation), do: Map.delete(row, :simulation), else: row

        row =
          if is_nil(r.turn_count),
            do: Map.drop(row, [:turn_count, :incomplete_turn]),
            else: row

        row = %{
          row
          | error: if(report.imported, do: r.error, else: diagnostic(r.error)),
            scores: Enum.map(r.scores, &encode_score(&1, reasons))
        }

        if max == 0, do: row, else: Map.put(row, :output_preview, preview(r.output, max))
      end

    doc = %{
      format: "exagent.eval_report",
      version: @version,
      exagent: to_string(Application.spec(:exagent, :vsn)),
      created_at: report.created_at,
      suite: report.suite,
      mode: if(report.mode == :record_missing, do: :record, else: report.mode),
      evaluators: report.evaluators,
      cases: report.cases,
      results: rows,
      warnings:
        for(
          {:judge_same_model, name} <- Map.get(report.summary, :warnings, []),
          do: %{type: "judge_same_model", evaluator: name}
        )
    }

    report.summary |> encode_reliability() |> Map.merge(doc) |> portable_map()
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

  defp encode_score(score, reasons) do
    score
    |> Map.delete(:fixture_error)
    |> Map.put_new(:error, false)
    |> Map.update!(:reason, &if(reasons, do: preview(&1, @max_reason)))
  end

  defp portable_map(doc) do
    with {:ok, json} <- Jason.encode(doc, maps: :strict),
         {:ok, map} <- Jason.decode(json, strings: :copy),
         true <- valid_document?(map),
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
    # Store and admission diagnostics also have local fields (version,
    # feature, etc.). A v1 reader only knows these three portable fields.
    (Fixtures.diagnostic(error) || ExAgent.ErrorProjection.diagnostic(error))
    |> Map.take([:type, :provider, :status])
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

  def from_map(%{"format" => "exagent.eval_report", "version" => v}) when v !== @version,
    do: {:error, {:unsupported_report_version, v}}

  def from_map(%{"format" => "exagent.eval_report", "version" => @version} = document) do
    with true <- valid_document?(document),
         # Reliability is recomputed below. Copy only slices in the retained fields.
         doc = document |> Map.drop(@reliability_fields) |> ExAgent.Retention.detach_slices(),
         :ok <- unique_attempts(doc["results"]),
         report = doc["results"] |> Enum.map(&decode_result/1) |> Report.new(),
         true <- Map.take(document, @reliability_fields) == encode_reliability(report.summary) do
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
           cases: Enum.map(doc["cases"], &keys(&1, @case_keys)),
           evaluators: Enum.map(doc["evaluators"], &keys(&1, @evaluator_keys))
       }}
    else
      false -> {:error, :invalid_report}
      {:error, _} = error -> error
    end
  end

  def from_map(_), do: {:error, :invalid_report}

  defp valid_document?(doc) do
    Record.exact?(doc, @top) and text?(doc["exagent"]) and nullable_text?(doc["suite"]) and
      nullable_text?(doc["created_at"]) and
      Enum.all?(@reliability_fields, &is_map(doc[&1])) and
      (is_nil(doc["mode"]) or Map.has_key?(@modes, doc["mode"])) and
      evaluators?(doc["evaluators"]) and
      unique_rows?(doc["cases"], &case?/1) and
      results?(doc["results"], doc["evaluators"]) and
      rows?(doc["warnings"], &warning?/1)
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

  defp rows?(rows, fun),
    do: is_list(rows) and not List.improper?(rows) and Enum.all?(rows, fun)

  defp unique_rows?(rows, fun),
    do: rows?(rows, fun) and Enum.uniq_by(rows, & &1["name"]) == rows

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

  defp evaluators?(rows),
    do: rows?(rows, &evaluator?/1) and Enum.uniq(rows) == rows

  defp evaluator?(m),
    do:
      Record.exact?(m, ~w(name threshold version)) and text?(m["name"]) and
        rate?(m["threshold"]) and (is_nil(m["version"]) or Record.text?(m["version"]))

  defp case?(m),
    do:
      Record.exact?(m, ~w(name digest verified)) and text?(m["name"]) and
        is_binary(m["digest"]) and Regex.match?(~r/\A[a-f0-9]{64}\z/, m["digest"]) and
        is_boolean(m["verified"])

  defp rate?(n), do: is_number(n) and n >= 0 and n <= 1
  defp text?(s), do: is_binary(s) and String.valid?(s)
  defp nullable_text?(s), do: is_nil(s) or text?(s)

  defp results?(rows, evaluators) do
    # The CLI can combine plans with distinct thresholds for the same name.
    # A grade must agree with at least one of the declared thresholds.
    thresholds =
      evaluators
      |> Enum.group_by(& &1["name"], & &1["threshold"])
      |> Map.new(fn {name, values} -> {name, Enum.min_max(values)} end)

    rows?(rows, &result?(&1, thresholds))
  end

  defp result?(r, thresholds) do
    is_map(r) and row_fields?(Map.delete(r, "output_preview")) and
      text?(r["case"]) and Record.positive?(r["attempt"]) and is_boolean(r["passed"]) and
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
      coverage?(r["token_coverage"]) and
      (r["token_coverage"]["input"] == "unknown" or not is_nil(r["input_tokens"])) and
      (r["token_coverage"]["output"] == "unknown" or not is_nil(r["output_tokens"])) and
      (is_nil(r["grading"]) or grading?(r["grading"])) and
      unique_rows?(r["scores"], &score?(&1, thresholds))
  end

  defp row_fields?(%{"simulation" => %{"stop" => stop, "usage" => usage} = sim} = row) do
    Record.exact?(sim, ~w(stop usage)) and Map.has_key?(@simulation_stops, stop) and
      (is_nil(usage) or grading?(usage)) and row_fields?(Map.delete(row, "simulation"))
  end

  defp row_fields?(%{"turn_count" => turns, "incomplete_turn" => incomplete} = row),
    do:
      Record.positive?(turns) and is_boolean(incomplete) and
        (not incomplete or not is_nil(row["error"])) and
        Record.exact?(Map.drop(row, ["turn_count", "incomplete_turn"]), @fields)

  defp row_fields?(row), do: Record.exact?(row, @fields)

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
        text?(w["evaluator"])

  defp diagnostic?(nil), do: true

  defp diagnostic?(%{"type" => t} = d) do
    text?(t) and Map.keys(d) -- ~w(type provider status) == [] and
      (not Map.has_key?(d, "status") or d["status"] in 100..599) and
      (not Map.has_key?(d, "provider") or ExAgent.ErrorProjection.valid_provider?(d["provider"]))
  end

  defp diagnostic?(_), do: false

  defp score?(s, thresholds) when is_map_key(s, "diagnostic") do
    s["error"] == true and s["score"] == 0 and s["passed"] == false and
      not is_nil(Fixtures.diagnostic(s["diagnostic"])) and
      score?(Map.delete(s, "diagnostic"), thresholds)
  end

  defp score?(s, thresholds),
    do:
      Record.exact?(s, @score_fields) and text?(s["name"]) and
        nullable_text?(s["reason"]) and byte_size(s["reason"] || "") <= @max_reason and
        (map_size(thresholds) == 0 or Map.has_key?(thresholds, s["name"])) and
        grade?(s["score"], s["passed"], s["error"], thresholds[s["name"]])

  defp grade?(score, false, true, _), do: score == 0
  defp grade?(nil, nil, false, _), do: true
  defp grade?(score, passed, false, nil), do: rate?(score) and is_boolean(passed)
  defp grade?(score, true, false, {low, _}), do: rate?(score) and score >= low
  defp grade?(score, false, false, {_, high}), do: rate?(score) and score < high
  defp grade?(_, _, _, _), do: false
end
