defmodule Mix.Tasks.Exagent.Eval.Capture do
  use Mix.Task

  @shortdoc "Capture a settled, authorized C7 turn for offline replay"
  @moduledoc stability: :candidate
  @moduledoc """
  Run `mix exagent.eval.capture --run ID --suite NAME` to add a redacted case
  and cassette to an existing suite. The suite's `c:ExAgent.Eval.Suite.capture/1`
  callback authorizes and reads the source and supplies a redactor. Use
  `--fixtures DIR` to select the same fixture directory as replay.

  **Stability — Candidate.**
  """

  alias ExAgent.{Options, Eval.Capture}
  alias Mix.Tasks.Exagent.Eval, as: EvalTask

  @switches [run: [:string, :keep], suite: [:string, :keep], fixtures: [:string, :keep]]

  @impl true
  def run(args) do
    case execute(args) do
      0 -> :ok
      code -> System.halt(code)
    end
  end

  @doc false
  def execute(args) do
    with {:ok, opts} <- options(args),
         _ <- Mix.Task.run("app.start"),
         {:ok, suite} <- suite(opts[:suite]),
         {:ok, details, capture_opts} <- source(suite, opts[:run]),
         {:ok, target, suite_opts} <- setup(suite, Keyword.delete(opts, :run)),
         {:ok, files} <- Capture.from_run(details, target, capture_opts ++ suite_opts) do
      Mix.shell().info("Captured #{files.case} and #{files.fixture}")
      0
    else
      {:error, reason} -> failure(reason)
      _ -> failure(:capture_unavailable)
    end
  rescue
    error in ArgumentError ->
      Mix.shell().error(Exception.message(error))
      2
  end

  defp options(args) do
    case OptionParser.parse(args, strict: @switches) do
      {opts, [], []} when opts != [] ->
        {:ok,
         Options.validate!(opts, "exagent.eval.capture", Keyword.keys(@switches), [:run, :suite])}

      _ ->
        {:error, :usage}
    end
  end

  defp suite(name) do
    case EvalTask.suites(name) do
      [suite] ->
        if function_exported?(suite, :capture, 1),
          do: {:ok, suite},
          else: {:error, :capture_not_configured}

      _ ->
        {:error, :select_one_suite}
    end
  end

  defp source(suite, id) do
    case suite.capture(id) do
      {:ok, %{run_id: ^id} = details, opts} -> {:ok, details, opts}
      {:error, :unauthorized} = error -> error
      _ -> {:error, :capture_source_unavailable}
    end
  rescue
    _ -> {:error, :capture_source_unavailable}
  catch
    _, _ -> {:error, :capture_source_unavailable}
  end

  defp setup(suite, opts) do
    {options, dir} = EvalTask.suite_options(suite, opts)

    case suite.target(opts) do
      %ExAgent{} = target ->
        {:ok, target,
         [suite: suite.__eval_suite__(), dir: dir, run_opts: Keyword.get(options, :run_opts, [])]}

      _ ->
        {:error, {:unsupported, :capture_target}}
    end
  rescue
    _ -> {:error, :capture_target_unavailable}
  catch
    _, _ -> {:error, :capture_target_unavailable}
  end

  defp failure(:usage) do
    Mix.shell().error("Usage: mix exagent.eval.capture --run ID --suite NAME")
    2
  end

  defp failure({:capture_body_unavailable, body, cause} = reason) do
    Mix.shell().error("Capture failed (#{inspect(reason)}). #{missing_body(body, cause)}")
    2
  end

  defp failure(:missing_input) do
    Mix.shell().error(
      "Capture failed (:missing_input). Pass a text `:input` from the suite callback and return its replacement from the redactor."
    )

    2
  end

  defp failure(reason) do
    Mix.shell().error("Capture failed (#{inspect(reason)})")
    2
  end

  defp missing_body(:journal, :diagnostics_required),
    do: "Read the authorized source with `Continuation.get/3` and `diagnostics: true`."

  defp missing_body(:input, :purged),
    do:
      "The starting prompt was purged. Pass a synthetic `:input` from the suite callback if the other bodies are available. " <>
        "For future failures, set `:retain_failed_turn` on the source continuation."

  defp missing_body(:input, :never_retained),
    do:
      "The journal has no starting text prompt. Pass a synthetic `:input` from the suite callback."

  defp missing_body(body, cause) do
    explanation =
      case cause do
        :purged -> "was purged from the journal"
        :withheld -> "was withheld by a guardrail"
        :retention_limit -> "was omitted at a retention limit"
        :projected -> "was replaced by a projection"
        :never_retained -> "was never retained by the journal"
      end

    next =
      if cause == :purged,
        do: " For future failures, set `:retain_failed_turn` on the source continuation.",
        else: ""

    "#{body_name(body)} #{explanation}. Script the incident with synthetic data in an offline Eval." <>
      next
  end

  defp body_name({:model_response, step}), do: "The model response at step #{step}"
  defp body_name({:tool_result, call}), do: "The tool result for #{call}"
end
