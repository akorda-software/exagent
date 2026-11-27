defmodule Mix.Tasks.Exagent.Eval do
  use Mix.Task
  @shortdoc "Replay evaluation suites and apply a baseline or pass-rate gate"
  @moduledoc stability: :candidate
  @moduledoc """
  Discovers evals/**/*_eval.exs. Replay is the default. Use --record or
  --record-missing explicitly to write cassettes. See the testing guide.

  **Stability — Candidate.**

  Saved reports and JSON output omit output previews and evaluator reasons.
  Text reports omit reasons and show portable diagnostics. Pass
  `--include-content` to include report content. Cassette redaction is separate.
  Replay matching errors identify the case and attempt as `fixture_miss` or
  `fixture_ambiguous`. The terminal prints the corresponding recording command.
  `--format json|junit` writes the report to stdout and sends host startup,
  task diagnostics and console logs to stderr. Pass `--output PATH` to write
  the selected format to a file. `--save PATH` writes a separate JSON baseline.

  Exit codes:

  * 0 when every enabled gate passes.
  * 1 when the pass rate is below `--min-pass-rate`,
    pass^k at the largest shared k is below `--min-pass-all`, or
    `--baseline` finds a regressed verdict or a significant regression on
    comparable cases. `--no-fail-on-regression` disables the baseline gate.
  * 2 when the suite has no emitted grades or target errors, an enabled
    baseline gate has no comparable case pairs with evidence, the configuration
    is invalid, a cassette is missing, unreadable or unwritten, a replay misses
    (including nested reviews), or the replay guard denies a live model request.

  The pass-rate threshold defaults to 1.0 when neither threshold is supplied.
  Pass both switches to require both thresholds.
  With `CI=true`, simulated suites and the `--min-pass-all` gate require replay.
  """
  alias ExAgent.{Eval, Fixture}
  alias ExAgent.Eval.{Capture, Fixtures, Report, Result}

  @switches [
    suite: :string,
    only: :string,
    repeat: :integer,
    fixtures: :string,
    record: :boolean,
    record_missing: :boolean,
    live: :boolean,
    allow_ci_record: :boolean,
    save: :string,
    output: :string,
    include_content: :boolean,
    baseline: :string,
    min_pass_rate: :float,
    min_pass_all: :float,
    fail_on_regression: :boolean,
    format: :string
  ]
  @parser_switches Enum.map(@switches, fn {key, type} -> {key, [type, :keep]} end)

  @impl true
  def run(args) do
    case execute(args) do
      0 -> :ok
      code -> System.halt(code)
    end
  end

  @doc false
  def execute(args) do
    opts =
      OptionParser.parse!(args, strict: @parser_switches)
      |> case do
        {opts, []} -> ExAgent.Options.validate!(opts, "exagent.eval", Keyword.keys(@switches))
        _ -> raise ArgumentError, "unexpected positional arguments"
      end

    format = opts[:format] || "text"
    if format not in ~w(text json junit), do: raise(ArgumentError, "invalid report format")

    check_report_paths!(opts)

    case format do
      "text" -> evaluate(opts, format, Process.group_leader())
      _ -> machine_output(fn device -> evaluate(opts, format, device) end)
    end
  rescue
    e ->
      Mix.shell().error(Exception.message(e))
      2
  end

  defp check_report_paths!(opts) do
    for {left, right} <- [save: :output, baseline: :output, baseline: :save],
        first = opts[left],
        second = opts[right],
        same_path?(first, second) do
      raise ArgumentError, "--#{left} and --#{right} must use distinct paths"
    end
  end

  defp same_path?(left, right) do
    case {file_identity(left), file_identity(right)} do
      {{:ok, first}, {:ok, second}} -> first == second
      _ -> Path.expand(left) == Path.expand(right)
    end
  end

  defp file_identity(path) do
    with {:ok, stat} <- File.stat(path),
         do: {:ok, {stat.major_device, stat.minor_device, stat.inode}}
  end

  defp evaluate(opts, format, device) do
    modes = Enum.filter([:record, :record_missing, :live], &opts[&1])
    if length(modes) > 1, do: raise(ArgumentError, "select one execution mode")
    mode = List.first(modes) || :replay

    if mode in [:record, :record_missing] and System.get_env("CI") == "true" and
         !opts[:allow_ci_record],
       do: raise(ArgumentError, "CI recording requires --allow-ci-record")

    if mode == :live, do: Mix.shell().info("LIVE evaluation: provider requests are enabled")

    if mode in [:record, :record_missing],
      do: Mix.shell().info("Recording fixtures in #{opts[:fixtures] || "evals/fixtures"}")

    min_all = opts[:min_pass_all]
    min_rate = Keyword.get(opts, :min_pass_rate, if(is_nil(min_all), do: 1.0))

    if min_rate != nil and (min_rate < 0 or min_rate > 1),
      do: raise(ArgumentError, "invalid minimum pass rate")

    if min_all != nil and (min_all < 0 or min_all > 1),
      do: raise(ArgumentError, "invalid minimum pass-all rate")

    if mode != :replay and System.get_env("CI") == "true" and min_all != nil,
      do: raise(ArgumentError, "--min-pass-all requires recorded cassettes in CI")

    baseline =
      if opts[:baseline] do
        with {:ok, map} <- Jason.decode(File.read!(opts[:baseline])),
             {:ok, report} <- Report.from_map(map) do
          report
        else
          {:error, {:duplicate_attempt, _}} ->
            raise ArgumentError, "invalid baseline: duplicate case attempt"

          _ ->
            raise ArgumentError, "invalid baseline"
        end
      end

    guard = Fixture.allowed()

    if mode == :replay,
      do: Fixture.deny_live_models(allow: guard || [ExAgent.Models.Test, ExAgent.Models.Fallback])

    denials = Fixture.denials()

    try do
      with_started_app(format, fn ->
        reports(opts, format, device, mode, min_rate, baseline, denials)
      end)
    after
      if mode == :replay do
        if guard, do: Fixture.deny_live_models(allow: guard), else: Fixture.allow_live_models()
      end
    end
  end

  defp reports(opts, format, device, mode, min_rate, baseline, denials) do
    plans = plans(opts, mode)
    if mode == :replay, do: Enum.each(plans, &preflight/1)

    if mode != :replay and System.get_env("CI") == "true" and simulated?(plans),
      do: raise(ArgumentError, "simulated evaluations require recorded cassettes in CI")

    reports =
      Enum.map(plans, fn {m, cases, options} ->
        report = Eval.run(m.target(opts), cases, options)
        %{report | suite: m.__eval_suite__()}
      end)

    report = combine(reports)
    include_content = Keyword.get(opts, :include_content, false)
    {:ok, json} = Report.to_map(report, include_content: include_content)
    check_report_paths!(opts)
    if opts[:save], do: File.write!(opts[:save], Jason.encode!(json))
    rendered = render_report(format, report, json, include_content)

    cond do
      opts[:output] -> File.write!(opts[:output], [rendered, "\n"])
      format == "text" -> Mix.shell().info(rendered)
      true -> IO.puts(device, rendered)
    end

    denied = Fixture.denials() - denials

    if denied > 0,
      do: Mix.shell().error("Replay denied #{denied} live model request(s) outside the fixtures")

    matching_errors =
      for result <- report.results, diagnostic = Fixtures.diagnostic(result) do
        Mix.shell().error(
          "#{inspect(result.case)} ##{result.attempt} #{Fixtures.message(diagnostic)}"
        )
      end

    if denied > 0 or matching_errors != [] or Enum.any?(report.results, &fixture_error?/1) do
      2
    else
      gate = if opts[:fail_on_regression] != false, do: baseline_gate(baseline, report), else: 0
      gate = if gate == 0, do: pass_rate_gate(report.summary, min_rate), else: gate
      if gate == 0, do: pass_all_gate(report.summary, opts[:min_pass_all]), else: gate
    end
  end

  defp with_started_app("text", run) do
    Mix.Task.run("app.start")
    run.()
  end

  defp with_started_app(_, run) do
    start_app_on_stderr()
    stderr_console(stdout_handlers(), run)
  end

  defp start_app_on_stderr do
    # Mix starts Logger again after loading the host's configuration. Point
    # the handler it will install at stderr before any application starts.
    Mix.Task.run("app.config")
    previous = Application.fetch_env(:logger, :default_handler)

    handler =
      case previous do
        :error ->
          if :console in Application.get_env(:logger, :backends, [:console]) do
            Keyword.take(Application.get_env(:logger, :console, []) || [], [:level])
          end

        {:ok, handler} ->
          handler
      end

    redirect = stderr_default(handler)
    if redirect, do: Application.put_env(:logger, :default_handler, redirect, persistent: true)

    # Start callbacks inherit their IO device from the application controller.
    controller = Process.whereis(:application_controller)
    {:group_leader, leader} = Process.info(controller, :group_leader)
    Process.group_leader(controller, Process.group_leader())

    try do
      Mix.Task.run("app.start")
    after
      Process.group_leader(controller, leader)

      if redirect do
        case previous do
          :error -> Application.delete_env(:logger, :default_handler, persistent: true)
          {:ok, old} -> Application.put_env(:logger, :default_handler, old, persistent: true)
        end
      end
    end
  end

  defp stderr_default(handler) when is_list(handler) do
    config = handler |> Keyword.get(:config, []) |> Map.new()

    if Keyword.get(handler, :module, :logger_std_h) == :logger_std_h and
         Map.get(config, :type, :standard_io) == :standard_io and not Map.has_key?(config, :file) do
      Keyword.put(handler, :config, Map.put(config, :type, :standard_error))
    end
  end

  defp stderr_default(_), do: nil

  defp machine_output(fun) do
    device = Process.group_leader()
    stderr = Process.whereis(:standard_error)

    stderr_console(stdout_handlers(), fn ->
      Process.group_leader(self(), stderr)

      try do
        fun.(device)
      after
        Process.group_leader(self(), device)
        Logger.flush()
      end
    end)
  end

  defp stdout_handlers do
    for %{module: :logger_std_h, config: %{type: :standard_io}} = handler <-
          :logger.get_handler_config(),
        do: handler
  end

  defp stderr_console([], run), do: run.()

  defp stderr_console([%{id: id, module: module, config: config} = handler | rest], run) do
    :ok = :logger.remove_handler(id)

    try do
      :ok =
        :logger.add_handler(id, module, %{handler | config: %{config | type: :standard_error}})

      stderr_console(rest, run)
    after
      Logger.flush()
      _ = :logger.remove_handler(id)
      :ok = :logger.add_handler(id, module, handler)
    end
  end

  defp fixture_error?(%{fixture: :not_written}), do: true

  defp fixture_error?(%{error: error} = result) do
    cassette_error?(error) or fixture_failure?(error, 8) or
      Enum.any?(result.scores, &(&1[:fixture_error] == true))
  end

  defp cassette_error?(error) when error in [:fixture_missing, :invalid_fixture], do: true

  defp cassette_error?({reason, _}) when reason in [:unsupported_fixture_version, :fixture_limit],
    do: true

  defp cassette_error?(_), do: false

  # A fixture failure can be nested: an approval or output review wraps it.
  defp fixture_failure?(%ExAgent.RequestError{provider: :fixture}, _), do: true
  defp fixture_failure?(_, 0), do: false

  defp fixture_failure?(term, depth) when is_tuple(term),
    do: term |> Tuple.to_list() |> Enum.any?(&fixture_failure?(&1, depth - 1))

  defp fixture_failure?(term, depth) when is_list(term),
    do: Enum.any?(term, &fixture_failure?(&1, depth - 1))

  defp fixture_failure?(_, _), do: false

  @doc false
  def suites(name) do
    for path <- Path.wildcard("evals/**/*_eval.exs"),
        {m, _} <- Code.compile_file(path),
        function_exported?(m, :__eval_suite__, 0),
        name in [nil, m.__eval_suite__()],
        do: m
  end

  @doc false
  def suite_options(suite, opts) do
    options = if function_exported?(suite, :options, 0), do: suite.options(), else: []
    dir = opts[:fixtures] || options[:fixtures][:dir] || "evals/fixtures"
    {options, dir}
  end

  defp plans(opts, mode) do
    modules = suites(opts[:suite])
    if modules == [], do: raise(ArgumentError, "no matching evaluation suite")

    plans =
      for m <- modules do
        {options, dir} = suite_options(m, opts)
        cases = Enum.filter(m.cases(), &(opts[:only] in [nil, &1.name]))
        cases = cases ++ Capture.cases!(dir, m.__eval_suite__(), opts[:only])
        fixture = Keyword.merge(options[:fixtures] || [], dir: dir, mode: mode)
        options = Keyword.delete(options, :fixtures) |> Keyword.put(:evaluators, m.evaluators())
        options = if mode == :live, do: options, else: Keyword.put(options, :fixtures, fixture)

        options =
          if opts[:repeat], do: Keyword.put(options, :repeat, opts[:repeat]), else: options

        {m, cases, options}
      end

    names = for {_, cases, _} <- plans, c <- cases, do: c.name

    if names == [] or Enum.uniq(names) != names,
      do: raise(ArgumentError, "select suites with unique matching cases")

    plans
  end

  defp preflight({_m, cases, options}) do
    opts = options[:fixtures]

    for c <- cases do
      path = Fixtures.path(opts[:dir], c)

      with {:ok, f} <- Fixture.open(path, case: c.name) do
        result = Fixture.attempt(f, options[:repeat] || 1)
        Fixture.close(f)

        unless match?({:ok, _}, result),
          do: raise(ArgumentError, "missing fixture attempt: #{path}")
      else
        _ -> raise ArgumentError, "invalid or missing fixture: #{path}"
      end
    end
  end

  defp simulated?(plans) do
    Enum.any?(plans, fn {_, cases, _} ->
      Enum.any?(cases, &match?(%Eval.Scenario{simulator: %Eval.Simulator{}}, &1.input))
    end)
  end

  defp combine([report]), do: report

  defp combine([first | _] = reports) do
    report = reports |> Enum.flat_map(& &1.results) |> Report.new()

    %{
      report
      | mode: first.mode,
        created_at: first.created_at,
        cases: Enum.flat_map(reports, & &1.cases),
        evaluators: reports |> Enum.flat_map(& &1.evaluators) |> Enum.uniq()
    }
  end

  defp render_report("text", report, _json, include_content),
    do: "#{report.mode} evaluation\n" <> Report.format(report, include_content: include_content)

  defp render_report("json", _, json, _include_content), do: Jason.encode!(json)

  defp render_report("junit", report, _json, _include_content) do
    summary = report.summary
    failures = Enum.count(report.results, &Result.failed?/1)
    skipped = summary.runs - summary.passed - failures

    cases =
      Enum.map(report.results, fn r ->
        diagnostic = Fixtures.diagnostic(r)

        status =
          cond do
            r.passed ->
              ""

            diagnostic ->
              ~s|<failure type="#{diagnostic.type}" message="#{Fixtures.message(diagnostic)}"/>|

            Result.failed?(r) ->
              "<failure/>"

            true ->
              "<skipped/>"
          end

        name =
          r.case
          |> String.replace("&", "&amp;")
          |> String.replace("\"", "&quot;")
          |> String.replace("<", "&lt;")
          |> String.replace(">", "&gt;")

        "<testcase name=\"#{name} ##{r.attempt}\">#{status}</testcase>"
      end)

    "<testsuite tests=\"#{summary.runs}\" failures=\"#{failures}\" skipped=\"#{skipped}\">#{Enum.join(cases)}</testsuite>"
  end

  defp baseline_gate(nil, _report), do: 0

  defp baseline_gate(baseline, report) do
    case Report.compare(baseline, report) do
      %{verdict: :no_common_cases} ->
        Mix.shell().error("Baseline gate has no shared case names")
        2

      %{verdict: :no_comparable_cases} = comparison ->
        Mix.shell().error(
          "Baseline gate has no comparable case pairs " <>
            "(#{length(comparison.changed_cases)} changed, " <>
            "#{length(comparison.unverified_cases)} unverified, " <>
            "#{length(comparison.ungraded_cases)} ungraded)"
        )

        2

      %{verdict: :regressed} ->
        1

      %{significant_regressions: [_ | _]} ->
        1

      _ ->
        0
    end
  end

  defp pass_rate_gate(%{errors: 0, grading_coverage: %{scored: 0}}, _min_rate) do
    Mix.shell().error("Pass-rate gate has no evaluated attempts or target errors")
    2
  end

  defp pass_rate_gate(%{pass_rate: rate}, min_rate) when is_number(min_rate) and rate < min_rate,
    do: 1

  defp pass_rate_gate(_summary, _min_rate), do: 0

  defp pass_all_gate(_summary, nil), do: 0

  defp pass_all_gate(%{reliability: reliability}, minimum) do
    {k, %{pass_all_k: rate}} = Enum.max_by(reliability, &elem(&1, 0))

    if rate < minimum do
      Mix.shell().error("Pass-all gate: pass^#{k} #{rate} is below #{minimum}")
      1
    else
      0
    end
  end
end
