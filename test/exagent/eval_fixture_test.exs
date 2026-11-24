defmodule ExAgent.EvalFixtureTest do
  use ExUnit.Case, async: false
  alias ExAgent.{Eval, Fixture, RequestError}
  alias ExAgent.Eval.{Case, Report}
  alias ExAgent.Message.Part
  alias ExAgent.Models.Test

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
      original =
        Jason.encode!(%{
          doc
          | "attempts" => [%{row | "interactions" => [], "grading" => List.duplicate(entry, n)}]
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
    {:ok, json} = Report.to_json(replay)
    refute Jason.encode!(json) =~ "private input"
    assert {:ok, loaded} = Report.from_json(json)
    assert loaded.results == replay.results
    assert loaded.summary == replay.summary
    assert {:error, _} = Report.from_json(Map.put(json, "summary", %{}))
    assert {:error, {:unsupported_report_version, 2}} = Report.from_json(%{json | "version" => 2})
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
        def cases, do: [ExAgent.Eval.Case.new("case", "task")]
        def evaluators, do: [ExAgent.Eval.judge(model: %ExAgent.Models.Test{label: Process.get(:verdict, "VERDICT: PASS")}, criteria: "correct")]
        def target(_), do: ExAgent.new(model: %ExAgent.Models.Test{label: "answer"})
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
      assert runner.(["--record", "--allow-ci-record", "--save", "base.json"]) == 0
      assert runner.(["--baseline", "base.json", "--format", "junit"]) == 0
      Process.put(:verdict, "VERDICT: FAIL")
      assert runner.(["--record", "--allow-ci-record", "--min-pass-rate", "0.0"]) == 0
      assert runner.(["--baseline", "base.json", "--min-pass-rate", "0.0"]) == 1
      assert runner.(["--min-pass-rate", "0.9"]) == 1
      assert runner.(["--min-pass-rate", "0.0"]) == 0
      [path] = Path.wildcard("evals/fixtures/*.json")
      doc = Jason.decode!(File.read!(path))
      [row] = doc["attempts"]
      File.write!(path, Jason.encode!(%{doc | "attempts" => [%{row | "grading" => []}]}))
      assert runner.(["--min-pass-rate", "0.0", "--save", "missing.json"]) == 2
      assert {:ok, report} = File.read!("missing.json") |> Jason.decode!() |> Report.from_json()
      assert report.summary.grading_error_runs == 1
    end)
  end

  test "CI rejects recording before suite discovery" do
    old = System.get_env("CI")
    on_exit(fn -> if old, do: System.put_env("CI", old), else: System.delete_env("CI") end)
    System.put_env("CI", "true")
    assert Mix.Tasks.Exagent.Eval.execute(["--record"]) == 2
  end
end
