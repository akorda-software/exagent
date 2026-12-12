defmodule ExAgent.EvalFixtureTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO
  alias ExAgent.{Eval, Fixture, RequestError, Store, Tool}
  alias ExAgent.Compaction.Summary
  alias ExAgent.Coordination.Composition
  alias ExAgent.Eval.{Case, Report}
  alias ExAgent.Message.{Part, Request}
  alias ExAgent.Models.Test
  alias ExAgent.Test.DocumentationSnippet

  @tag :tmp_dir
  test "cassette readers use the current run's reference and preserve the page and grep results",
       %{tmp_dir: dir} do
    alias ExAgent.Tool.OutputLimit
    alias ExAgent.Tool.ResultStore.ETS
    cache = start_supervised!(ETS)
    tool = Tool.new(name: "report", call: fn _, _ -> String.duplicate("row!", 400) end)
    call = fn name, args -> %Part.ToolCall{tool_name: name, tool_call_id: name, args: args} end

    reader = fn messages, _ ->
      ref =
        messages
        |> ExAgent.Message.parts()
        |> List.last()
        |> Map.fetch!(:content)
        |> OutputLimit.reference()

      {:tool_calls,
       [
         call.("read_result", %{"ref" => ref, "limit" => 4}),
         call.("grep_result", %{"ref" => ref, "pattern" => "!", "limit" => 1})
       ]}
    end

    model = %Test{script: [{:tool_calls, [call.("report", %{})]}, reader, "done"]}

    agent =
      ExAgent.new(
        model: model,
        tools: [tool],
        capabilities: [OutputLimit.new(max_bytes: 256, offload: {ETS, cache})]
      )

    path = Path.join(dir, "references.json")

    refs =
      for mode <- [:record, :replay, :record_missing] do
        {:ok, fixture} = Fixture.open(path, mode: mode, store_requests: true)
        result = run(agent, "go", fixture, mode == :replay)

        [preview, page, matches] =
          for %Part.ToolReturn{content: content} <- ExAgent.Message.parts(result.messages),
              do: content

        assert page == %{"text" => "row!", "next_offset" => 4}
        assert matches == %{"offsets" => [3], "next_offset" => 4}
        assert {:ok, stats} = Fixture.close(fixture)
        assert stats.hits == if(mode == :record, do: 0, else: 3)
        ref = OutputLimit.reference(preview)
        assert is_binary(ref)
        refute File.read!(path) =~ ref
        ref
      end

    assert length(Enum.uniq(refs)) == 3
  end

  @tag :tmp_dir
  test "buffered and streaming runs share redacted cassettes and strict request matching", %{
    tmp_dir: dir
  } do
    owner = self()

    agent =
      ExAgent.new(
        model: %Test{
          script: [
            fn _, _ ->
              send(owner, :called)
              "private"
            end
          ]
        }
      )

    redact = fn response -> %{response | parts: [%Part.Text{content: "safe answer"}]} end

    for stream <- [false, true] do
      path = Path.join(dir, "#{stream}.json")
      {:ok, f} = Fixture.open(path, mode: :record, store_requests: true, redact_response: redact)
      recorded = run(agent, "first", f, stream)
      assert recorded.output == "safe answer"
      assert_received :called
      assert {:ok, %{recorded: 1}} = Fixture.close(f)
      refute File.read!(path) =~ "private"
      {:ok, f} = Fixture.open(path)
      replayed = run(agent, "first", f, !stream)
      assert replayed.output == recorded.output
      assert replayed.usage == recorded.usage

      assert {:error,
              %{
                reason:
                  {:model_request_failed,
                   %RequestError{provider: :fixture, reason: {:fixture_miss, %{nearest: nearest}}}}
              }} = ExAgent.run(agent, "second", fixture: f)

      assert nearest =~ "/messages/"
      assert {:ok, %{hits: 1, misses: 1}} = Fixture.close(f)
      refute_received :called
    end
  end

  defp run(agent, input, f, false) do
    {:ok, result} = ExAgent.run(agent, input, fixture: f)
    result
  end

  defp run(agent, input, f, true) do
    {:result, result} = agent |> ExAgent.run_stream(input, fixture: f) |> Enum.at(-1)
    result
  end

  @tag :tmp_dir
  test "record_missing reuses matched responses, prunes obsolete entries and preserves the prior file on failure",
       %{tmp_dir: dir} do
    path = Path.join(dir, "case.json")
    agent = ExAgent.new(model: %Test{label: "old"})
    {:ok, f} = Fixture.open(path, mode: :record)
    for input <- ["a", "b"], do: assert({:ok, _} = ExAgent.run(agent, input, fixture: f))
    assert {:ok, %{recorded: 2}} = Fixture.close(f)
    {:ok, f} = Fixture.open(path, mode: :record_missing)
    changed = ExAgent.new(model: %Test{label: "new"})
    assert ExAgent.run!(changed, "b", fixture: f) == "old"
    assert ExAgent.run!(changed, "c", fixture: f) == "new"
    assert {:ok, %{recorded: 1, hits: 1, pruned: 1}} = Fixture.close(f)
    saved = File.read!(path)
    {:ok, f} = Fixture.open(path, mode: :record)
    broken = ExAgent.new(model: %Test{script: [:invalid]})
    assert {:error, _} = ExAgent.run(broken, "a", fixture: f)
    assert {:error, :not_written} = Fixture.close(f)
    assert File.read!(path) == saved
    doc = Jason.decode!(saved)

    for {bad, reason} <- [
          {Map.put(doc, "extra", true), :invalid_fixture},
          {%{doc | "version" => 9}, {:unsupported_fixture_version, 9}}
        ] do
      File.write!(path, Jason.encode!(bad))
      assert {:error, ^reason} = Fixture.open(path)
    end
  end

  @tag :tmp_dir
  test "record_missing bounds recordings and hits across both attempt sections", %{tmp_dir: dir} do
    path = Path.join(dir, "full.json")
    agent = ExAgent.new(model: %Test{})
    {:ok, f} = Fixture.open(path, mode: :record)
    {:ok, _} = ExAgent.run(agent, "cached", fixture: f)
    {:ok, _} = Fixture.close(f)
    doc = Jason.decode!(File.read!(path))
    [row] = doc["attempts"]
    [entry] = row["interactions"]

    for n <- [1023, 1024] do
      entries = Enum.map(1..n, &%{entry | "ordinal" => &1})

      original =
        Jason.encode!(%{
          doc
          | "attempts" => [%{row | "interactions" => [], "grading" => entries}]
        })

      File.write!(path, original)
      {:ok, f} = Fixture.open(path, mode: :record_missing)
      {:ok, _} = ExAgent.run(agent, "new", fixture: f)
      grading = %{f | section: "grading"}
      for _ <- 1..1023, do: assert({:ok, _} = Fixture.lookup(grading, %{}, entry["fingerprint"]))

      if n == 1024 do
        assert {:error, {:fixture_limit, :interactions}} =
                 Fixture.lookup(grading, %{}, entry["fingerprint"])

        assert {:error, :not_written} = Fixture.close(f)
        assert File.read!(path) == original
      else
        assert {:ok, %{hits: 1023, recorded: 1}} = Fixture.close(f)
      end

      assert {:ok, reopened} = Fixture.open(path)
      assert {:ok, _} = Fixture.close(reopened)
    end
  end

  test "guard rejects a target that discards run options before dispatch" do
    owner = self()
    Fixture.deny_live_models(allow: [])
    on_exit(&Fixture.allow_live_models/0)

    agent =
      ExAgent.new(
        model: %Test{
          script: [
            fn _, _ ->
              send(owner, :called)
              "secret"
            end
          ]
        }
      )

    report = Eval.run(fn input, _ -> ExAgent.run(agent, input) end, [Case.new("ignored", "go")])

    assert [%{error: {:model_request_failed, %RequestError{reason: :live_model_denied}}}] =
             report.results

    refute_received :called
  end

  @tag :tmp_dir
  test "three attempts replay both target and reasoning judge and round trip through JSON", %{
    tmp_dir: dir
  } do
    owner = self()

    target =
      ExAgent.new(
        model: %Test{
          script: [
            fn _, _ ->
              send(owner, :target)
              "correct"
            end
          ]
        }
      )

    judge =
      Eval.judge(
        model: %Test{
          script: [
            fn _, _ ->
              send(owner, :grade)
              "The earlier FAIL was incorrect.\nVERDICT: PASS\n"
            end
          ]
        },
        criteria: "correct"
      )

    c = Case.new("one", "private input")
    opts = [evaluators: [judge], repeat: 3]

    assert [%{error: :fixture_missing} | _] =
             Eval.run(target, [c], opts ++ [fixtures: [dir: dir]]).results

    recorded = Eval.run(target, [c], opts ++ [fixtures: [dir: dir, mode: :record]])
    assert recorded.summary.passed == 3

    for _ <- 1..3 do
      assert_received :target
      assert_received :grade
    end

    [file] = Path.wildcard(Path.join(dir, "*.json"))

    assert Enum.all?(
             Jason.decode!(File.read!(file))["attempts"],
             &match?(%{"grading" => [_], "interactions" => [_]}, &1)
           )

    replay = Eval.run(target, [c], opts ++ [fixtures: [dir: dir]])
    assert replay.summary.passed == 3
    refute_received :target
    refute_received :grade
    {:ok, json} = Report.to_map(replay, include_content: true)
    refute Jason.encode!(json) =~ "private input"
    assert {:ok, loaded} = Report.from_map(json)
    assert loaded.results == replay.results
    assert loaded.summary == replay.summary
    assert {:error, _} = Report.from_map(Map.put(json, "summary", %{}))
    assert {:error, {:unsupported_report_version, 5}} = Report.from_map(%{json | "version" => 5})
  end

  @tag :tmp_dir
  test "a missing judge retry can be recorded without calling the first reviewer again",
       %{tmp_dir: dir} do
    target = ExAgent.new(model: %Test{label: "answer"})
    script = ["PASS / FAIL", "FAIL: missing total"]

    run = fn mode, replies ->
      judge = Eval.judge(model: %Test{script: replies}, criteria: "Total", reasoning: false)

      Eval.run(target, [Case.new("one", "go")],
        evaluators: [judge],
        fixtures: [dir: dir, mode: mode]
      )
    end

    recorded = run.(:record, script)
    assert [%{grading: %{requests: 2}, scores: grades}] = recorded.results
    assert [%{passed: false, reason: "missing total"}] = grades

    # A 3.2.0 cassette could have stopped after the ambiguous response.
    [file] = Path.wildcard(Path.join(dir, "*.json"))
    doc = Jason.decode!(File.read!(file))
    [attempt] = doc["attempts"]

    [first] =
      Enum.filter(
        attempt["grading"],
        &match?([%{"content" => "PASS / FAIL"}], &1["response"]["parts"])
      )

    prior = Jason.encode!(%{doc | "attempts" => [%{attempt | "grading" => [first]}]})
    File.write!(file, prior)

    assert [miss] = run.(:replay, script).results
    assert %{type: "fixture_miss"} = diagnostic = Eval.Fixtures.diagnostic(miss)
    assert File.read!(file) == prior

    assert [%{scores: ^grades}] = run.(:record_missing, ["FAIL: missing total"]).results
    replay = run.(:replay, script)
    assert [%{scores: ^grades, grading: %{requests: 2}}] = replay.results
    assert %{comparable_case_count: 1} = Report.compare(recorded, replay)
    message = Eval.Fixtures.message(diagnostic)
    assert message =~ "--record-missing"
    assert message =~ "--record "
  end

  @tag :tmp_dir
  test "Mix runner discovers a suite, persists a baseline and enforces both gates", %{
    tmp_dir: dir
  } do
    File.cd!(dir, fn ->
      File.mkdir_p!("evals")

      File.write!("evals/example_eval.exs", """
      defmodule ExampleFixtureSuite do
        use ExAgent.Eval.Suite, name: "example"
        alias ExAgent.Eval
        alias ExAgent.Models.Test

        def cases, do: [Eval.Case.new("case", "task", expected: Process.get(:expected, "answer"))]
        def evaluators do
          [Eval.equals(), Eval.judge(model: %Test{label: "VERDICT: PASS"}, criteria: "correct")]
        end
        def target(_), do: ExAgent.new(model: %Test{label: Process.get(:answer, "answer")})
      end
      """)

      runner = fn args ->
        try do
          Mix.Tasks.Exagent.Eval.execute(args)
        after
          :code.delete(ExampleFixtureSuite)
          :code.purge(ExampleFixtureSuite)
        end
      end

      assert runner.([]) == 2
      assert runner.(["--record", "--allow-ci-record", "--save", "once.json"]) == 0

      for duplicate <- [
            ~w(--repeat 2 --repeat 1),
            ~w(--fail-on-regression --no-fail-on-regression),
            ~w(--format json --format=text)
          ] do
        assert runner.(duplicate) == 2
      end

      five = ["--repeat", "5"]
      assert runner.(["--record", "--allow-ci-record", "--save", "base.json"] ++ five) == 0
      assert runner.(["--baseline", "base.json", "--format", "junit"] ++ five) == 0
      Process.put(:answer, "other")
      assert runner.(["--record", "--allow-ci-record", "--min-pass-rate", "0.0"] ++ five) == 0
      # 5/5 to 0/5 is a significant regression; 1/1 to 0/1 is not.
      assert runner.(["--baseline", "base.json", "--min-pass-rate", "0.0"] ++ five) == 1
      assert runner.(["--baseline", "once.json", "--min-pass-rate", "0.0"]) == 0
      assert runner.(["--min-pass-rate", "0.9"]) == 1
      assert runner.(["--min-pass-rate", "0.0"]) == 0
      [path] = Path.wildcard("evals/fixtures/*.json")
      doc = Jason.decode!(File.read!(path))
      [row | _] = doc["attempts"]
      File.write!(path, Jason.encode!(%{doc | "attempts" => [%{row | "grading" => []}]}))
      assert runner.(["--min-pass-rate", "0.0", "--save", "missing.json"]) == 2
      assert {:ok, report} = File.read!("missing.json") |> Jason.decode!() |> Report.from_map()
      assert report.summary.grading_error_runs == 1

      # Changing the expected answer leaves no comparable pairs, even with ten attempts.
      Process.delete(:answer)
      ten = ~w(--repeat 10 --record --allow-ci-record)
      assert runner.(ten ++ ~w(--save original.json)) == 0
      Process.put(:expected, "other")
      drift = ten ++ ~w(--min-pass-rate 0.0 --baseline original.json)

      assert capture_io(:stderr, fn -> assert runner.(drift) == 2 end) =~
               "Baseline gate has no comparable case pairs (1 changed, 0 unverified, 0 ungraded)"

      assert runner.(drift ++ ~w(--no-fail-on-regression)) == 0

      original = File.read!("original.json") |> Jason.decode!()
      unverified = put_in(original, ["cases", Access.at(0), "verified"], false)
      File.write!("unverified.json", Jason.encode!(unverified))

      assert capture_io(:stderr, fn ->
               assert runner.(~w(--baseline unverified.json --min-pass-rate 0.0 --repeat 10)) == 2
             end) =~
               "Baseline gate has no comparable case pairs (0 changed, 1 unverified, 0 ungraded)"
    end)
  end

  @tag :tmp_dir
  test "combined suites retain evaluator versions and gate on their comparable subset", %{
    tmp_dir: dir
  } do
    runner = &mix_eval(&1, [FirstEvalSuite, SecondEvalSuite])

    File.cd!(dir, fn ->
      File.mkdir_p!("evals")

      File.write!("evals/multi_eval.exs", """
      defmodule FirstEvalSuite do
        use ExAgent.Eval.Suite, name: "first"
        alias ExAgent.Eval
        def cases, do: [Eval.Case.new("first", "task", expected: "answer")]
        def evaluators, do: [Eval.equals(name: "matches")]
        def target(_), do: ExAgent.new(model: %ExAgent.Models.Test{label: "answer"})
      end

      defmodule SecondEvalSuite do
        use ExAgent.Eval.Suite, name: "second"
        alias ExAgent.Eval
        def cases, do: [Eval.Case.new("second", "task", expected: Process.get(:expected, "answer"))]
        def evaluators, do: [Eval.contains(name: "matches")]
        def target(_), do: ExAgent.new(model: %ExAgent.Models.Test{label: "answer"})
      end
      """)

      assert runner.(~w(--record --allow-ci-record --save both.json --repeat 5)) == 0
      assert {:ok, baseline} = File.read!("both.json") |> Jason.decode!() |> Report.from_map()

      assert [%{name: "matches", version: first}, %{name: "matches", version: second}] =
               baseline.evaluators

      assert is_binary(first) and is_binary(second) and first != second
      assert %{comparable_case_count: 2} = Report.compare(baseline, baseline)

      assert runner.(~w(--suite first --save first.json)) == 0

      assert capture_io(:stderr, fn ->
               assert runner.(~w(--suite second --baseline first.json)) == 2
             end) =~ "Baseline gate has no shared case names"

      Process.put(:expected, "other")
      gate = ~w(--baseline both.json --repeat 5)
      assert runner.(gate ++ ~w(--min-pass-rate 0.0)) == 0
      assert runner.(gate ++ ~w(--min-pass-rate 0.9)) == 1
    end)
  end

  test "CI rejects recording before suite discovery" do
    old = System.get_env("CI")
    on_exit(fn -> if old, do: System.put_env("CI", old), else: System.delete_env("CI") end)
    System.put_env("CI", "true")
    assert Mix.Tasks.Exagent.Eval.execute(["--record"]) == 2
  end

  @tag :tmp_dir
  test "machine formats isolate console logs and write the selected output file", %{tmp_dir: dir} do
    File.cd!(dir, fn ->
      File.mkdir_p!("evals")

      File.write!("evals/logged_eval.exs", """
      defmodule LoggedEvalSuite do
        use ExAgent.Eval.Suite, name: "logged"
        require Logger
        alias ExAgent.{Eval, Models.Test}
        def cases, do: [Eval.Case.new("answer", "task", expected: "ok")]
        def evaluators, do: [Eval.equals()]
        def target(_) do
          Logger.warning("host evaluation log")
          IO.puts("host evaluation progress")
          ExAgent.new(model: %Test{label: "ok"})
        end
      end
      """)

      runner = &mix_eval(&1, LoggedEvalSuite)

      {{0, ""}, stderr} =
        with_io(:stderr, fn ->
          with_io(fn ->
            runner.(
              ~w(--record --allow-ci-record --format junit --output results.xml --save baseline.json)
            )
          end)
        end)

      assert stderr =~ "host evaluation log"
      assert stderr =~ "host evaluation progress"
      assert File.read!("results.xml") =~ ~r/\A<testsuite .*<\/testsuite>\n\z/
      baseline = File.read!("baseline.json")
      assert %{"results" => [_]} = Jason.decode!(baseline)

      File.ln_s!("baseline.json", "baseline-alias.json")
      File.ln!("baseline.json", "baseline-hardlink.json")
      File.ln_s!(".", "report-dir")

      for {flag, path} <- [
            {"--output", "baseline-alias.json"},
            {"--save", "./baseline.json"},
            {"--save", "baseline-alias.json"},
            {"--output", "baseline-hardlink.json"},
            {"--output", "report-dir/baseline.json"}
          ] do
        assert {{2, ""}, stderr} =
                 with_io(:stderr, fn ->
                   with_io(fn ->
                     runner.(["--format", "json", "--baseline", "baseline.json", flag, path])
                   end)
                 end)

        assert stderr =~ "--baseline and #{flag} must use distinct paths"
        assert File.read!("baseline.json") == baseline
      end

      for format <- ~w(json junit) do
        assert {{2, ""}, stderr} =
                 with_io(:stderr, fn ->
                   with_io(fn ->
                     runner.([
                       "--format",
                       format,
                       "--baseline",
                       "baseline.json",
                       "--output",
                       "./baseline.json"
                     ])
                   end)
                 end)

        assert stderr =~ "--baseline and --output must use distinct paths"
        assert File.read!("baseline.json") == baseline

        assert {{0, stdout}, stderr} =
                 with_io(:stderr, fn -> with_io(fn -> runner.(["--format", format]) end) end)

        assert stderr =~ "host evaluation log"
        refute stdout =~ "host evaluation"

        if format == "json",
          do: assert(%{"results" => [_]} = Jason.decode!(stdout)),
          else: assert(stdout =~ ~r/\A<testsuite .*<\/testsuite>\n\z/)
      end
    end)
  end

  @tag :tmp_dir
  test "machine stdout contains only the report when Mix starts the host", %{tmp_dir: dir} do
    File.mkdir!(Path.join(dir, "evals"))
    File.mkdir!(Path.join(dir, "lib"))

    File.write!(Path.join(dir, "mix.exs"), """
    defmodule ColdEvalHost.MixProject do
      use Mix.Project
      def project, do: [app: :cold_eval_host, version: "0.0.0"]
      def application, do: [mod: {ColdEvalHost, []}, extra_applications: [:logger, :exagent]]
    end
    """)

    File.write!(Path.join(dir, "lib/cold_eval_host.ex"), """
    defmodule ColdEvalHost do
      use Application
      require Logger
      def start(_, _) do
        IO.puts("host boot progress")
        Logger.warning("host boot log")
        Supervisor.start_link([], strategy: :one_for_one)
      end
    end
    """)

    File.write!(Path.join(dir, "evals/cold_eval.exs"), """
    defmodule ColdEvalSuite do
      use ExAgent.Eval.Suite, name: "cold"
      require Logger
      def cases, do: [ExAgent.Eval.Case.new("ok", "task", expected: "ok")]
      def evaluators, do: [ExAgent.Eval.equals()]
      def target(_) do
        IO.puts("host evaluation progress")
        Logger.warning("host evaluation log")
        ExAgent.new(model: %ExAgent.Models.Test{label: "ok"})
      end
    end
    """)

    paths =
      Path.join([Mix.Project.build_path(), "lib", "*", "ebin"])
      |> Path.wildcard()
      |> Enum.flat_map(&["-pa", &1])

    script = ~S"""
    Mix.start()
    ExUnit.start(autorun: false)
    [format] = System.argv()

    {code, diagnostics} = ExUnit.CaptureIO.with_io(:stderr, fn ->
      Mix.Project.in_project(:cold_eval_host, File.cwd!(), [], fn _ ->
        false = Enum.any?(Application.started_applications(), &match?({:cold_eval_host, _, _}, &1))
        Mix.Tasks.Exagent.Eval.execute(["--record", "--allow-ci-record", "--format", format])
      end)
    end)

    File.write!("diagnostics.log", diagnostics)
    System.halt(code)
    """

    for format <- ~w(json junit) do
      {stdout, code} =
        System.cmd(System.find_executable("elixir"), paths ++ ["-e", script, "--", format],
          cd: dir,
          env: [{"MIX_BUILD_PATH", nil}, {"MIX_DEPS_PATH", nil}, {"ERL_FLAGS", "+S 2:2"}]
        )

      diagnostics = File.read!(Path.join(dir, "diagnostics.log"))
      assert code == 0, diagnostics

      for message <- [
            "host boot progress",
            "host boot log",
            "host evaluation progress",
            "host evaluation log"
          ],
          do: assert(diagnostics =~ message)

      if format == "json",
        do: assert(%{"results" => [_]} = Jason.decode!(stdout)),
        else: assert(stdout =~ ~r/\A<testsuite .*<\/testsuite>\n\z/)
    end
  end

  @tag :tmp_dir
  test "the CLI exits 2 when every evaluation abstains", %{tmp_dir: dir} do
    File.cd!(dir, fn ->
      File.mkdir_p!("evals")

      File.write!("evals/abstention_eval.exs", """
      defmodule AbstentionEvalSuite do
        use ExAgent.Eval.Suite, name: "abstention"
        alias ExAgent.{Eval, Models.Test}
        def cases, do: [Eval.Case.new("answer", "task")]
        def target(_), do: ExAgent.new(model: %Test{label: "answer"})
        def evaluators, do: [Eval.equals()]
      end
      """)

      runner = &mix_eval(&1, AbstentionEvalSuite)

      assert capture_io(:stderr, fn ->
               assert runner.(
                        ~w(--record --allow-ci-record --min-pass-rate 0.0 --save abstentions.json)
                      ) == 2
             end) =~ "Pass-rate gate has no evaluated attempts or target errors"

      assert capture_io(:stderr, fn ->
               assert runner.(~w(--baseline abstentions.json --format junit)) == 2
             end) =~ "1 ungraded"

      junit =
        capture_io(fn ->
          assert runner.(~w(--min-pass-all 0.0 --format junit)) == 2
        end)

      assert junit =~ ~s(tests="1" failures="0" skipped="1")
      assert junit =~ "<skipped/>"
    end)
  end

  @tag :tmp_dir
  test "the CLI uses pass^k at the largest shared k and CI only gates a replay", %{tmp_dir: dir} do
    File.cd!(dir, fn ->
      File.mkdir_p!("evals")

      File.write!("evals/reliability_eval.exs", """
      defmodule ReliabilityEvalSuite do
        use ExAgent.Eval.Suite, name: "reliability"
        alias ExAgent.{Eval, Models.Test}
        def cases do
          [Eval.Case.new("answer", "task", expected: "answer"),
           Eval.Case.new("steady", "steady", expected: "answer")]
        end
        def evaluators, do: [Eval.equals()]
        def target(_) do
          fn input, opts ->
            reply = if input == "steady" or opts[:fixture].attempt == 1, do: "answer", else: "wrong"
            ExAgent.run(ExAgent.new(model: %Test{label: reply}), input, opts)
          end
        end
      end
      """)

      runner = &mix_eval(&1, ReliabilityEvalSuite)
      assert runner.(~w(--record --allow-ci-record --repeat 2 --min-pass-rate 0.75)) == 0
      assert runner.(~w(--repeat 2)) == 1
      assert runner.(~w(--repeat 2 --min-pass-all 0.5)) == 0
      assert runner.(~w(--repeat 2 --min-pass-rate 0.75 --min-pass-all 0.5)) == 0
      assert runner.(~w(--repeat 2 --min-pass-rate 0.76 --min-pass-all 0.5)) == 1

      assert capture_io(:stderr, fn ->
               assert runner.(~w(--repeat 2 --min-pass-all 0.51)) == 1
             end) =~ "pass^2"

      assert runner.(~w(--min-pass-all 1.0)) == 0
      assert runner.(~w(--min-pass-all 1.1)) == 2

      previous_ci = System.get_env("CI")
      System.put_env("CI", "true")

      try do
        assert runner.(~w(--repeat 2 --min-pass-all 0.5)) == 0

        assert capture_io(:stderr, fn ->
                 assert runner.(~w(--live --min-pass-all 0)) == 2
               end) =~ "--min-pass-all requires recorded cassettes in CI"
      after
        if previous_ci, do: System.put_env("CI", previous_ci), else: System.delete_env("CI")
      end
    end)
  end

  @tag :tmp_dir
  test "CI simulated suites only dispatch from recorded cassettes", %{tmp_dir: dir} do
    File.cd!(dir, fn ->
      File.mkdir_p!("evals")

      File.write!("evals/simulated_eval.exs", """
      defmodule SimulatedEvalSuite do
        use ExAgent.Eval.Suite, name: "simulated"
        alias ExAgent.{Eval, Models.Test}
        def cases do
          opts = [model: %Test{script: ["question", "[STOP]"]}, persona: "client",
                  objective: "ask for the answer", stop_when: "answer received", allow_live: true]
          scenario = opts |> Eval.Simulator.new() |> Eval.Scenario.simulated()
          [Eval.Case.new("answer", scenario, expected: "answer")]
        end
        def target(_), do: ExAgent.new(model: %Test{label: "answer"})
        def evaluators, do: [Eval.equals()]
      end
      """)

      previous_ci = System.get_env("CI")

      try do
        runner = &mix_eval(&1, SimulatedEvalSuite)
        System.delete_env("CI")
        assert runner.(~w(--record)) == 0
        System.put_env("CI", "true")
        assert runner.(~w(--min-pass-all 1.0)) == 0

        for argv <- [~w(--live), ~w(--record --allow-ci-record)] do
          assert capture_io(:stderr, fn ->
                   assert runner.(argv) == 2
                 end) =~ "simulated evaluations require recorded cassettes in CI"
        end
      after
        if previous_ci, do: System.put_env("CI", previous_ci), else: System.delete_env("CI")
      end
    end)
  end

  @tag :tmp_dir
  test "the CLI exits 2 for a baseline with grading errors and keeps JUnit failures", %{
    tmp_dir: dir
  } do
    File.cd!(dir, fn ->
      File.mkdir_p!("evals")

      File.write!("evals/outage_eval.exs", """
      defmodule GraderOutageSuite do
        use ExAgent.Eval.Suite, name: "grader-outage"
        alias ExAgent.{Eval, Models.Test}
        def cases, do: [Eval.Case.new("answer", "task")]
        def target(_), do: ExAgent.new(model: %Test{label: "answer"})
        def evaluators do
          outage? = Process.get(:grader_outage, true)

          [
            Eval.evaluator("rubric", fn _ ->
              if outage?, do: {:error, "grader unavailable"}, else: true
            end, version: "rubric-1")
          ]
        end
      end
      """)

      runner = &mix_eval(&1, GraderOutageSuite)
      threshold = ~w(--min-pass-rate 0.0)
      baseline = threshold ++ ~w(--baseline outage.json)

      {record_exit, junit} =
        with_io(fn ->
          runner.(threshold ++ ~w(--record --allow-ci-record --save outage.json --format junit))
        end)

      assert capture_io(:stderr, fn ->
               assert runner.(baseline) == 2
             end) =~
               "Baseline gate has no comparable case pairs (0 changed, 0 unverified, 1 ungraded)"

      assert record_exit == 2
      assert junit =~ ~s(tests="1" failures="1" skipped="0")
      assert junit =~ "<failure/>"

      Process.put(:grader_outage, false)

      assert capture_io(:stderr, fn ->
               assert runner.(baseline) == 2
             end) =~ "1 ungraded"

      assert runner.(baseline ++ ~w(--no-fail-on-regression)) == 0
    end)
  end

  @tag :tmp_dir
  test "the CLI locates a missing target or grading recording in every format", %{tmp_dir: dir} do
    File.cd!(dir, fn ->
      File.mkdir_p!("evals")

      File.write!("evals/replay_miss_eval.exs", """
      defmodule ReplayMissSuite do
        use ExAgent.Eval.Suite, name: "replay-miss"
        alias ExAgent.{Eval, Models.Test}

        def cases, do: [Eval.Case.new("quote & review", "task")]

        def target(_) do
          ExAgent.new(model: %Test{label: "answer"}, instructions: Process.get(:target_prompt, "v1"))
        end

        def evaluators do
          grader = ExAgent.new(
            model: %Test{label: "pass"}, instructions: Process.get(:grader_prompt, "v1")
          )

          [Eval.evaluator("rubric", fn outcome ->
            # The status belongs to the replay even if the evaluator handles the error.
            _ = ExAgent.run(grader, "review", fixture: outcome.fixture)
            true
          end, version: "rubric-1")]
        end
      end
      """)

      runner = &mix_eval(&1, ReplayMissSuite)
      assert runner.(~w(--record --allow-ci-record)) == 0

      for changed <- [:target_prompt, :grader_prompt] do
        Process.put(changed, "private-replay-input")

        for format <- ~w(text json junit) do
          {{exit, stdout}, stderr} =
            with_io(:stderr, fn ->
              with_io(fn -> runner.(["--format", format]) end)
            end)

          assert exit == 2
          assert stderr =~ "quote & review"
          assert stderr =~ "#1"
          assert stderr =~ "fixture_miss"
          assert stderr =~ "--record-missing"
          refute stdout =~ "private-replay-input"
          refute stderr =~ "private-replay-input"

          case format do
            "text" ->
              assert stdout =~ "FAIL quote & review #1"
              assert stdout =~ "fixture_miss"
              assert stdout =~ "--record-missing"

            "json" ->
              assert %{"results" => [%{"case" => "quote & review", "attempt" => 1} = row]} =
                       doc = Jason.decode!(stdout)

              diagnostic = %{"type" => "fixture_miss", "provider" => "fixture"}

              case changed do
                :target_prompt ->
                  assert row["error"] == diagnostic

                :grader_prompt ->
                  assert is_nil(row["error"])

                  assert [%{"error" => true, "reason" => nil, "diagnostic" => ^diagnostic}] =
                           row["scores"]

                  tampered =
                    update_in(
                      doc,
                      ["results", Access.at(0), "scores", Access.at(0), "diagnostic"],
                      &Map.put(&1, "request", "private")
                    )

                  assert {:error, :invalid_report} = Report.from_map(tampered)
              end

              assert {:ok, report} = Report.from_map(doc)
              assert Report.format(report) =~ "fixture_miss"
              assert Report.to_map(report) == {:ok, doc}

            "junit" ->
              assert stdout =~ ~s(name="quote &amp; review #1")
              assert stdout =~ ~s(<failure type="fixture_miss")
              assert stdout =~ "--record-missing"
          end
        end

        assert runner.(~w(--record-missing --allow-ci-record)) == 0
        assert runner.([]) == 0
        Process.delete(changed)
        # Restore the baseline before independently changing the other section.
        assert runner.(~w(--record --allow-ci-record)) == 0
      end
    end)
  end

  @tag :tmp_dir
  test "runtime ambiguity fails the Eval gate even when the grader returns a pass", %{
    tmp_dir: dir
  } do
    File.cd!(dir, fn ->
      File.mkdir_p!("evals")

      File.write!("evals/ambiguity_eval.exs", """
      defmodule FixtureAmbiguitySuite do
        use ExAgent.Eval.Suite, name: "ambiguity"
        alias ExAgent.{Eval, Models.Test}

        def cases, do: [Eval.Case.new("ambiguous", "target")]
        def target(_), do: ExAgent.new(model: %Test{label: "answer"})

        def evaluators do
          grader = ExAgent.new(model: %Test{label: "pass"})
          twice = Process.get(:grade_twice, false)

          [Eval.evaluator("rubric", fn outcome ->
            _ = ExAgent.run(grader, "grade", fixture: outcome.fixture)
            if twice, do: ExAgent.run(grader, "grade", fixture: outcome.fixture)
            true
          end, version: "1")]
        end
      end
      """)

      runner = &mix_eval(&1, FixtureAmbiguitySuite)
      assert runner.(~w(--record --allow-ci-record)) == 0
      Process.put(:grade_twice, true)

      {{2, json}, stderr} =
        with_io(:stderr, fn ->
          with_io(fn -> runner.(~w(--format json --min-pass-rate 0)) end)
        end)

      assert stderr =~ ~s("ambiguous" #1 fixture_ambiguous)
      assert stderr =~ "mix exagent.eval --record."
      report = Jason.decode!(json)
      assert {:ok, restored} = Report.from_map(report)
      assert Report.to_map(restored) == {:ok, report}
      assert Report.format(restored) =~ "fixture_ambiguous"
      diagnostic = %{"type" => "fixture_ambiguous", "provider" => "fixture"}

      assert %{
               "results" => [
                 %{
                   "passed" => false,
                   "error" => nil,
                   "scores" => [%{"error" => true, "diagnostic" => ^diagnostic}]
                 }
               ]
             } = report
    end)
  end

  @tag :tmp_dir
  test "Mix reports keep excerpts and judge reasons out of CI by default", %{tmp_dir: dir} do
    File.cd!(dir, fn ->
      File.mkdir_p!("evals")

      File.write!("evals/private_eval.exs", """
      defmodule PrivateReportSuite do
        use ExAgent.Eval.Suite, name: "private"
        alias ExAgent.{Eval, Models.Test}
        def cases, do: [Eval.Case.new("excerpt", "PRIVATE INPUT")]
        def target(_), do: ExAgent.new(model: %Test{label: "PRIVATE EXCERPT CASSETTE MARKER"})
        def evaluators do
          [Eval.judge(model: %Test{label: "PRIVATE REASON CASSETTE MARKER\nVERDICT: FAIL"}, criteria: "correct")]
        end
        def options, do: [fixtures: [redact_response: &redact/1]]
        defp redact(response) do
          parts = Enum.map(response.parts, fn part ->
            %{part | content: String.replace(part.content, "CASSETTE MARKER", "[redacted]")}
          end)
          %{response | parts: parts}
        end
      end
      """)

      run = fn args ->
        capture_io(fn ->
          assert mix_eval(~w(--min-pass-rate 0.0) ++ args, PrivateReportSuite) == 0
        end)
      end

      record = ~w(--record --allow-ci-record)
      text = run.(record ++ ~w(--save baseline.json))
      assert text =~ "FAIL excerpt"
      refute text =~ "PRIVATE REASON"

      [cassette] = Path.wildcard("evals/fixtures/*.json")
      assert File.read!(cassette) =~ "[redacted]"
      refute File.read!(cassette) =~ "CASSETTE MARKER"

      saved = Jason.decode!(File.read!("baseline.json"))
      assert [row] = saved["results"]
      refute Map.has_key?(row, "output_preview")
      assert [%{"reason" => nil}] = row["scores"]
      assert {:ok, baseline} = Report.from_map(saved)
      assert baseline.summary.pass_rate == 0.0

      replay_bytes = run.(~w(--baseline baseline.json --format json))
      replay_json = Jason.decode!(replay_bytes)
      assert [replay] = replay_json["results"]
      refute Map.has_key?(replay, "output_preview")
      assert [%{"reason" => nil}] = replay["scores"]

      snippet =
        DocumentationSnippet.block(
          "docs/guides/testing.md",
          "## Replay an evaluation suite in CI",
          2
        )

      File.write!("replay.json", replay_bytes)

      for {path, report} <- [{"baseline.json", saved}, {"replay.json", replay_json}] do
        refute Map.has_key?(report, "summary")

        assert {summary, _} = DocumentationSnippet.eval(snippet, report_path: path)
        assert summary == %{runs: 1, pass_rate: 0.0}
      end

      opted_in = run.(record ++ ~w(--include-content --format json --save detailed.json))
      assert opted_in =~ "PRIVATE EXCERPT"
      assert opted_in =~ "PRIVATE REASON"
      assert [detailed] = Jason.decode!(File.read!("detailed.json"))["results"]
      assert detailed["output_preview"] == "PRIVATE EXCERPT [redacted]"
      assert [%{"reason" => reason}] = detailed["scores"]
      assert reason =~ "PRIVATE REASON"
      refute File.read!(cassette) =~ "CASSETTE MARKER"

      assert run.(record ++ ~w(--include-content)) =~ "PRIVATE REASON"
    end)
  end

  defp mix_eval(args, suites) do
    Mix.Tasks.Exagent.Eval.execute(args)
  after
    for suite <- List.wrap(suites) do
      :code.delete(suite)
      :code.purge(suite)
    end
  end

  defp deny_all do
    Fixture.deny_live_models(allow: [])
    on_exit(&Fixture.allow_live_models/0)
  end

  defp fixture_miss?(
         {:model_request_failed, %RequestError{provider: :fixture, reason: {:fixture_miss, _}}}
       ),
       do: true

  defp fixture_miss?(_), do: false

  defp tool_call(name, id), do: %Part.ToolCall{tool_name: name, tool_call_id: id, args: %{}}

  @tag :tmp_dir
  test "deterministic run and grading failures are recorded; the pass-rate gate decides replay",
       %{tmp_dir: dir} do
    File.cd!(dir, fn ->
      File.mkdir_p!("evals")

      File.write!("evals/failing_eval.exs", """
      defmodule FailingCasesSuite do
        use ExAgent.Eval.Suite, name: "failing"
        def cases, do: for(n <- ~w(good bad ungraded), do: ExAgent.Eval.Case.new(n, n))
        def evaluators do
          [ExAgent.Eval.evaluator("grade", fn o ->
            if o.output == "ungraded", do: {:error, "unparseable grade"}, else: true
          end)]
        end
        def target(_) do
          fn input, opts ->
            validators = if input == "bad", do: [fn _, _ -> {:retry, "no"} end], else: []
            ExAgent.new(model: %ExAgent.Models.Test{label: input}, output_validators: validators, output_retries: 0)
            |> ExAgent.run(input, opts)
          end
        end
      end
      """)

      assert mix_eval(~w(--record --allow-ci-record --min-pass-rate 0.3), FailingCasesSuite) == 0
      assert length(Path.wildcard("evals/fixtures/*.json")) == 3
      assert mix_eval(~w(--min-pass-rate 0.3), FailingCasesSuite) == 0
      assert mix_eval([], FailingCasesSuite) == 1
      assert mix_eval(~w(--only bad), FailingCasesSuite) == 1
      assert mix_eval(~w(--only ungraded), FailingCasesSuite) == 2

      # record_missing cannot read a cassette: a fixture error, not a gate failure.
      [path | _] = Path.wildcard("evals/fixtures/*.json")
      File.write!(path, Jason.encode!(%{Jason.decode!(File.read!(path)) | "version" => 9}))

      assert mix_eval(
               ~w(--record-missing --allow-ci-record --min-pass-rate 0.0 --save r.json),
               FailingCasesSuite
             ) == 2

      assert "not_written" in for(
               r <- Jason.decode!(File.read!("r.json"))["results"],
               do: r["fixture"]
             )
    end)
  end

  @tag :tmp_dir
  test "a live request the replay guard denies fails the run with exit 2 even when absorbed",
       %{tmp_dir: dir} do
    File.cd!(dir, fn ->
      File.mkdir_p!("evals")

      File.write!("evals/grader_eval.exs", """
      defmodule DeniedGraderSuite do
        use ExAgent.Eval.Suite, name: "grader"
        def cases, do: [ExAgent.Eval.Case.new("one", "a")]
        def target(_), do: ExAgent.new(model: %ExAgent.Models.Test{label: "x"})
        def evaluators do
          grader = ExAgent.new(model: %ExAgent.Models.Test{label: "PASS"})
          [ExAgent.Eval.evaluator("grader", fn o ->
            case ExAgent.run(grader, "grade: " <> o.output) do
              {:ok, %{output: out}} -> out == "PASS"
              {:error, _} -> {:error, "grader unavailable"}
            end
          end)]
        end
      end
      """)

      assert mix_eval(~w(--record --allow-ci-record), DeniedGraderSuite) == 0
      deny_all()
      denials = Fixture.denials()
      assert mix_eval(~w(--min-pass-rate 0.0), DeniedGraderSuite) == 2
      assert Fixture.denials() == denials + 1
    end)
  end

  @tag :tmp_dir
  test "a custom model-backed evaluator replays through the outcome fixture", %{tmp_dir: dir} do
    owner = self()

    grader =
      ExAgent.new(
        model: %Test{
          script: [
            fn _, _ ->
              send(owner, :graded)
              "PASS"
            end
          ]
        }
      )

    evaluator =
      Eval.evaluator("grader", fn o ->
        ExAgent.run!(grader, "grade: " <> o.output, fixture: o.fixture) == "PASS"
      end)

    for mode <- [:record, :replay] do
      if mode == :replay, do: deny_all()
      target = ExAgent.new(model: %Test{label: "x"})
      opts = [evaluators: [evaluator], fixtures: [dir: dir, mode: mode]]

      assert [%{passed: true, fixture: ^mode}] =
               Eval.run(target, [Case.new("one", "a")], opts).results
    end

    assert_received :graded
    refute_received :graded
  end

  @tag :tmp_dir
  test "a target that bypasses the fixture is not written", %{tmp_dir: dir} do
    agent = ExAgent.new(model: %Test{label: "x"})
    target = fn input, _opts -> ExAgent.run(agent, input) end
    report = Eval.run(target, [Case.new("one", "a")], fixtures: [dir: dir, mode: :record])

    assert [
             %{
               fixture: :not_written,
               passed: false,
               error:
                 {:model_request_failed,
                  %RequestError{provider: :fixture, reason: :fixture_bypassed}}
             }
           ] = report.results

    assert Path.wildcard(Path.join(dir, "*.json")) == []
  end

  @tag :tmp_dir
  test "workflow root_options fixture records and replays every step", %{tmp_dir: dir} do
    owner = self()
    start_supervised!({Store.ETS, name: __MODULE__})
    ref = &%{"id" => &1, "version" => "1"}

    codec = %{
      dump: fn m -> {:ok, %{"index" => m.index}} end,
      load: fn m, data -> {:ok, %{m | index: data["index"]}} end
    }

    steps =
      for id <- ~w(A B) do
        model = %Test{
          script: [
            fn _, _ ->
              send(owner, {:step, id})
              "out " <> id
            end
          ]
        }

        %{
          id: id,
          agent: ExAgent.new(model: model),
          definition: ref.(id),
          policy: ref.("policy"),
          model_ref: ref.("model"),
          output_ref: ref.("output"),
          model_codec: codec
        }
      end

    definition = Composition.new(id: "wf", version: "1", steps: steps)

    config = fn id ->
      %{
        store: Store.scoped({Store.ETS, __MODULE__}, "eval-fixture"),
        id: id,
        policy: ref.("policy"),
        durability: :ephemeral,
        expires_at: nil,
        lease_ms: 60_000
      }
    end

    path = Path.join(dir, "wf.json")
    {:ok, f} = Fixture.open(path, mode: :record)

    assert {:ok, recorded} =
             Composition.run(definition, "go",
               continuation: config.("rec"),
               root_options: [fixture: f]
             )

    assert {:ok, %{recorded: 2}} = Fixture.close(f)
    assert_received {:step, "A"}
    assert_received {:step, "B"}

    assert %{"attempts" => [%{"interactions" => [a, b]}]} = Jason.decode!(File.read!(path))
    assert %{"path" => ["composition", "wf", "1", "A"], "ordinal" => 1} = a
    assert %{"path" => ["composition", "wf", "1", "B"], "ordinal" => 1} = b

    deny_all()
    {:ok, f} = Fixture.open(path)

    assert {:ok, replayed} =
             Composition.run(definition, "go",
               continuation: config.("rep"),
               root_options: [fixture: f]
             )

    assert replayed.output == recorded.output
    assert {:ok, %{hits: 2, misses: 0}} = Fixture.close(f)
    refute_received {:step, _}
  end

  @tag :tmp_dir
  test "approver reviews record and replay through the run's fixture and fail closed on a miss",
       %{tmp_dir: dir} do
    owner = self()

    reviewer = %Test{
      script: [
        fn _, _ ->
          send(owner, :reviewed)
          "ALLOW fine"
        end
      ]
    }

    approve = ExAgent.Judge.approver(model: reviewer, policy: "Writes are fine.")

    write =
      Tool.new(
        name: "write",
        parameters_json_schema: %{type: "object"},
        call: fn _, _ -> "ok" end
      )

    agent =
      ExAgent.new(
        model: %Test{script: [{:tool_calls, [tool_call("write", "w1")]}, "done"]},
        tools: [write]
      )

    opts = [permissions: ExAgent.Permissions.new!(rules: [{"write", :ask}]), approve: approve]
    path = Path.join(dir, "approve.json")
    {:ok, f} = Fixture.open(path, mode: :record)
    assert {:ok, %{output: "done"}} = ExAgent.run(agent, "go", [fixture: f] ++ opts)
    assert {:ok, %{recorded: 3}} = Fixture.close(f)
    assert_received :reviewed
    deny_all()
    {:ok, f} = Fixture.open(path)
    assert {:ok, %{output: "done"}} = ExAgent.run(agent, "go", [fixture: f] ++ opts)
    assert {:ok, %{hits: 3, misses: 0}} = Fixture.close(f)
    refute_received :reviewed

    # A changed policy misses: the run fails instead of escalating to a denial.
    changed = Keyword.put(opts, :approve, ExAgent.Judge.approver(model: reviewer, policy: "No."))
    {:ok, f} = Fixture.open(path)

    assert {:error, %{reason: {:tool_approval_failed, "write", {:exit, reason}}}} =
             ExAgent.run(agent, "go", [fixture: f] ++ changed)

    assert fixture_miss?(reason)
    Fixture.close(f)

    assert {:model_request_failed, %RequestError{provider: :fixture, reason: :live_model_denied}} =
             catch_exit(approve.(tool_call("write", "w2")))

    refute_received :reviewed
  end

  @tag :tmp_dir
  test "a compaction summarizer run replays through the calling run's fixture", %{tmp_dir: dir} do
    owner = self()

    summarizer =
      ExAgent.new(
        model: %Test{
          script: [
            fn _, _ ->
              send(owner, :summarized)
              "S"
            end
          ]
        }
      )

    compaction =
      ExAgent.Compaction.capability(Summary,
        threshold_tokens: 50,
        keep_recent: 4,
        summarize: fn old -> ExAgent.run!(summarizer, "summarize #{length(old)}") end
      )

    agent = ExAgent.new(model: %Test{label: "done"}, capabilities: [compaction])
    history = for i <- 1..20, do: %Request{parts: [%Part.User{content: "turn #{i} lorem ipsum"}]}
    path = Path.join(dir, "compaction.json")
    {:ok, f} = Fixture.open(path, mode: :record)

    assert {:ok, %{output: "done"}} =
             ExAgent.run(agent, "go", fixture: f, message_history: history)

    assert {:ok, %{recorded: 2}} = Fixture.close(f)
    assert_received :summarized
    deny_all()
    {:ok, f} = Fixture.open(path)

    assert {:ok, %{output: "done"}} =
             ExAgent.run(agent, "go", fixture: f, message_history: history)

    assert {:ok, %{hits: 2, misses: 0}} = Fixture.close(f)
    refute_received :summarized
  end

  @tag :tmp_dir
  test "fixture review failures are never accepted or absorbed", %{tmp_dir: dir} do
    reviewed = fn criteria ->
      validator =
        ExAgent.Judge.output_validator(
          model: %Test{label: "PASS"},
          criteria: criteria,
          on_error: :accept
        )

      ExAgent.new(model: %Test{label: "x"}, output_validators: [validator])
    end

    path = Path.join(dir, "validator.json")
    {:ok, f} = Fixture.open(path, mode: :record)
    {:ok, _} = ExAgent.run(reviewed.("a"), "go", fixture: f)
    {:ok, _} = Fixture.close(f)
    {:ok, f} = Fixture.open(path)

    assert {:error, %{reason: {:output_validation_failed, {:judge_failed, reason}}}} =
             ExAgent.run(reviewed.("b"), "go", fixture: f)

    assert fixture_miss?(reason)
    Fixture.close(f)

    # A tool absorbs its child's miss; the first miss still decides the attempt.
    helper = ExAgent.new(model: %Test{label: "helped"})

    ask =
      Tool.new(
        name: "ask",
        takes_ctx: true,
        parameters_json_schema: %{"type" => "object"},
        call: fn ctx, _ ->
          _ = ExAgent.run_child(ctx, helper, :persistent_term.get({__MODULE__, :prompt}))
          {:ok, "noted"}
        end
      )

    on_exit(fn -> :persistent_term.erase({__MODULE__, :prompt}) end)

    target =
      ExAgent.new(
        model: %Test{script: [{:tool_calls, [tool_call("ask", "a1")]}, "done"]},
        tools: [ask]
      )

    runs =
      for {prompt, mode} <- [{"v1", :record}, {"v2", :replay}] do
        :persistent_term.put({__MODULE__, :prompt}, prompt)
        Eval.run(target, [Case.new("absorbed", "go")], fixtures: [dir: dir, mode: mode])
      end

    assert [[%{error: nil, output: "done"}], [%{passed: false, error: error}]] =
             Enum.map(runs, & &1.results)

    assert fixture_miss?(error)
  end

  @tag :tmp_dir
  test "the fingerprint includes the static model binding and excludes the timeout", %{
    tmp_dir: dir
  } do
    owner = self()

    transport = fn request ->
      send(owner, :http)

      body = %{
        "id" => "fx",
        "model" => "fingerprint-fixture",
        "choices" => [
          %{
            "index" => 0,
            "message" => %{"role" => "assistant", "content" => "old answer"},
            "finish_reason" => "stop"
          }
        ],
        "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1}
      }

      {request,
       Req.Response.new(
         status: 200,
         headers: [{"content-type", "application/json"}],
         body: Jason.encode!(body)
       )}
    end

    agent = fn model_opts, timeout ->
      model =
        [
          model: %{
            provider: :openrouter,
            id: "fingerprint-fixture",
            capabilities: %{
              tools: %{enabled: true},
              reasoning: %{enabled: true, effort: %{supported: true, values: ["low", "high"]}}
            },
            extra: %{wire: %{protocol: "openai_chat"}}
          },
          api_key: "synthetic",
          base_url: "https://fixture.invalid/v1",
          profile: :openrouter_chat_tools_v1,
          reasoning_mode: :enabled,
          reasoning_effort: "low",
          provider_options: [openrouter_provider: %{only: ["anthropic"], allow_fallbacks: false}],
          http_options: [adapter: ExAgent.Test.ReqTransport.bind(transport)]
        ]
        |> Keyword.merge(model_opts)
        |> ExAgent.Models.ReqLLM.new()

      ExAgent.new(model: model, model_settings: [timeout: timeout])
    end

    path = Path.join(dir, "binding.json")
    {:ok, f} = Fixture.open(path, mode: :record)
    {:ok, _} = ExAgent.run(agent.([], 10_000), "go", fixture: f)
    {:ok, _} = Fixture.close(f)
    assert_received :http
    {:ok, f} = Fixture.open(path)
    assert {:ok, %{output: "old answer"}} = ExAgent.run(agent.([], 20_000), "go", fixture: f)
    {:ok, _} = Fixture.close(f)

    for changed <- [
          [reasoning_effort: "high"],
          [base_url: "https://other.invalid/v1"],
          [provider_options: [openrouter_provider: %{only: ["openai"], allow_fallbacks: true}]]
        ] do
      {:ok, f} = Fixture.open(path)
      assert {:error, %{reason: reason}} = ExAgent.run(agent.(changed, 10_000), "go", fixture: f)
      assert fixture_miss?(reason), inspect(changed)
      Fixture.close(f)
    end

    refute_received :http
  end

  test "the reasoning judge tolerates verdict formatting but not other text" do
    run = fn reply ->
      judge = Eval.judge(model: %Test{label: reply}, criteria: "correct")

      report =
        Eval.run(ExAgent.new(model: %Test{label: "x"}), [Case.new("c", "go")],
          evaluators: [judge]
        )

      [%{scores: [score]}] = report.results
      score
    end

    for reply <- [
          "Looks right.\n**VERDICT: PASS**",
          "Looks right.\n**Verdict: pass.**",
          "Fine.\nVERDICT: PASS.",
          "Fine.\nVerdict: pass"
        ],
        do: assert(%{passed: true} = run.(reply), reply)

    for reply <- [
          "Fine.\nPass rate is fine",
          "Fine.\nVERDICT: PASS because it is right",
          "Fine.\n**Verdict: pass.** FAIL"
        ],
        do: assert(%{error: true} = run.(reply), reply)
  end

  @tag :tmp_dir
  test "deterministic tool call ids have the shape of live ids", %{tmp_dir: dir} do
    noop =
      Tool.new(name: "noop", parameters_json_schema: %{type: "object"}, call: fn _, _ -> "ok" end)

    agent =
      ExAgent.new(
        model: %Test{
          script: [{:tool_calls, [%Part.ToolCall{tool_name: "noop", args: %{}}]}, "done"]
        },
        tools: [noop]
      )

    {:ok, f} = Fixture.open(Path.join(dir, "ids.json"), mode: :record)
    {:ok, result} = ExAgent.run(agent, "go", fixture: f)
    {:ok, _} = Fixture.close(f)

    assert [id] =
             for(
               %Part.ToolCall{tool_call_id: id} <- ExAgent.Message.parts(result.messages),
               do: id
             )

    assert id =~ ~r/\Acall_[A-Za-z0-9_-]{22}\z/
  end

  @tag :tmp_dir
  test "saved report content is opt-in and reports load in a fresh VM", %{tmp_dir: dir} do
    note = Eval.evaluator("note", fn _ -> {false, String.duplicate("é", 3000)} end)
    judge = Eval.judge(model: %Test{label: "fine\nVERDICT: PASS"}, criteria: "correct")
    target = ExAgent.new(model: %Test{label: "x"})

    report =
      Eval.run(target, [Case.new("one", "go")],
        evaluators: [note, judge],
        fixtures: [dir: dir, mode: :record]
      )

    assert {:ok, %{"results" => [private]}} = Report.to_map(report)
    refute Map.has_key?(private, "output_preview")
    assert Enum.all?(private["scores"], &is_nil(&1["reason"]))

    assert {:ok, %{"results" => [^private]}} =
             Report.to_map(report, output_preview: 8, reasons: true)

    assert {:ok, %{"results" => [%{"output_preview" => "x", "scores" => scores}]} = json} =
             Report.to_map(report, include_content: true)

    assert %{"reason" => reason} = Enum.find(scores, &(&1["name"] == "note"))
    assert byte_size(reason) == 2048
    assert String.valid?(reason)

    assert {:ok, %{"results" => [^private]}} =
             Report.to_map(report, include_content: true, output_preview: 0, reasons: false)

    path = Path.join(dir, "baseline.json")
    File.write!(path, Jason.encode!(json))

    paths =
      Path.join([Mix.Project.build_path(), "lib", "*", "ebin"])
      |> Path.wildcard()
      |> Enum.flat_map(&["-pa", &1])

    script = ~S"""
    {:ok, r} = File.read!(hd(System.argv())) |> Jason.decode!() |> ExAgent.Eval.Report.from_map()
    IO.puts("LOADED #{r.summary.runs} #{hd(r.results).fixture}")
    """

    {output, status} =
      System.cmd(System.find_executable("elixir"), paths ++ ["-e", script, path],
        stderr_to_stdout: true
      )

    assert status == 0, output
    assert output =~ "LOADED 1 record"
  end
end
