defmodule ExAgent.Judge do
  @moduledoc stability: :candidate
  @moduledoc """
  A second model that reviews the agent's work: final answers before they are
  accepted, and tool calls before they run.

  **Stability — Candidate.**

  ## Review final answers

      check =
        ExAgent.Judge.output_validator(
          model: reviewer_model,
          criteria: "Answers every question asked, cites the tool results it relies on."
        )

      ExAgent.new(model: model, tools: tools, output_validators: [check], output_retries: 2)

  The reviewer sees a bounded text transcript of the conversation (the latest
  user message and the most recent entries) and the final answer, and replies
  PASS or FAIL with feedback. For a reply in another format, Judge sends one
  reminder using the model state returned by that review. On FAIL the feedback
  goes back to the agent, which answers again using the `:output_retries` budget. The
  run fails with `{:output_retries_exhausted, _}`
  if the answer never passes. In an ordinary run, `ExAgent.run_child/4` charges
  the review to the run's usage and limits. With a persisted continuation the
  review runs separately, under the scope's deadline, and its usage is not
  added. If the run or an ancestor sets a model request, token, cost or
  concurrency limit, validation fails before sending the review, even when
  capacity remains.

  ## Review tool calls

      approve =
        ExAgent.Judge.approver(
          model: reviewer_model,
          policy: "Reading is fine. Writes only inside /tmp. Never delete files.",
          escalate: &MyApp.ask_a_human/1
        )

      ExAgent.run(agent, prompt, permissions: perms, approve: approve)

  Use it as the `:approve` callback for tools whose permission is `:ask`. The
  reviewer sees the tool name and arguments and answers ALLOW, DENY or ASK; ASK
  calls `:escalate` (a human, for example), and without one the call is denied.
  Each review is a separate run whose usage is not added to the agent's run,
  and it counts toward the reviewed tool's timeout (see `approver/1`).

  The reviewer is a model: it can be wrong or manipulated by content it reviews.
  Keep hard limits in `ExAgent.Permissions` and in the tools themselves.
  Telemetry: `[:exagent, :judge, :verdict]` with metadata `%{kind, verdict}`
  (`kind` is `:output` or `:approval`).
  """

  alias ExAgent.ExecutionScope
  alias ExAgent.Message.Transcript
  alias ExAgent.Tool.OutputLimit

  @max_approval_args_bytes 8_192

  # A fixture replay miss or a guard denial of a review.
  defguardp fixture_failure?(reason)
            when is_tuple(reason) and tuple_size(reason) == 2 and
                   elem(reason, 0) == :model_request_failed and
                   is_struct(elem(reason, 1), ExAgent.RequestError) and
                   :erlang.map_get(:provider, elem(reason, 1)) == :fixture

  @output_instructions """
  You review an AI agent's final answer before it reaches the user. Judge it
  only against the criteria and the conversation shown. Reply with one line:
  PASS, or FAIL followed by specific, actionable feedback for the agent.
  """

  @approval_instructions """
  You review a tool call an AI agent wants to make, against a policy. Reply with
  one line: ALLOW if the policy clearly permits it, DENY if the policy forbids
  it, or ASK if a human should decide. Add a short reason after the word.
  """

  @doc """
  An output validator (see `ExAgent.new/1` `:output_validators`) that asks
  `:model` whether the final answer meets `:criteria`.

  Criteria must be valid UTF-8 and contain a non-whitespace character.

  Options: `:model` and `:criteria` (required); `:model_settings`;
  `:max_transcript_bytes` (default `24_000`); `:on_error`, `:accept` (default)
  or `:fail`, when the reviewer fails or twice replies in another format. The
  run fails if its deadline, usage or concurrency limits, strict accounting,
  or cancellation stop the reviewer. For a durable run with model limits,
  validation detects the conflict after the executor's request and returns
  `{:error, {:judge_failed, :continuation_child_descriptor_required}}` even
  with `on_error: :accept`. Under an `ExAgent.Fixture` the review replays from the
  run's fixture; a replay miss or a `:live_model_denied` review fails with
  `{:judge_failed, {:model_request_failed, %ExAgent.RequestError{provider: :fixture}}}`
  even with `on_error: :accept`.
  Unknown or duplicate options raise `ArgumentError` when the validator is built.
  """
  @spec output_validator(keyword()) :: ExAgent.output_validator()
  def output_validator(opts) do
    label = "Judge.output_validator"
    keys = [:model, :criteria, :model_settings, :max_transcript_bytes, :on_error]
    ExAgent.Options.validate!(opts, label, keys, [:model, :criteria])

    {model, settings, criteria} = reviewer_options!(opts, :criteria, label)
    max_bytes = Keyword.get(opts, :max_transcript_bytes, 24_000)
    on_error = Keyword.get(opts, :on_error, :accept)
    bytes? = is_integer(max_bytes) and max_bytes >= 1_024
    ExAgent.Options.check!(bytes?, label, :max_transcript_bytes, "an integer of at least 1024")
    ExAgent.Options.check!(on_error in [:accept, :fail], label, :on_error, ":accept or :fail")

    reviewer = reviewer(model, settings, @output_instructions)

    fn output, ctx ->
      prompt =
        "Criteria:\n#{criteria}\n\nConversation (may be shortened):\n<conversation>\n" <>
          Transcript.render(ctx.messages || [], max_bytes) <>
          "\n</conversation>\n\nFinal answer to review:\n<answer>\n" <>
          shorten(Transcript.text(output), max_bytes) <> "\n</answer>"

      case verdict(ctx, reviewer, prompt, ~w(PASS FAIL)) do
        {:ok, "PASS", _reason} ->
          telemetry(:output, :pass)
          :ok

        {:ok, "FAIL", reason} ->
          telemetry(:output, :fail)

          {:retry,
           "A reviewer checked your final answer and asked for changes: " <>
             if(reason == "", do: "it does not meet the requirements.", else: reason) <>
             "\nRevise your work and give your complete final answer again."}

        {:error, reason} ->
          telemetry(:output, :error)

          # Never pass an unreviewed answer because the run itself ran out or
          # its fixture could not supply the review.
          if on_error == :accept and not run_limit?(reason) and not fixture_failure?(reason),
            do: :ok,
            else: {:error, {:judge_failed, reason}}
      end
    end
  end

  @doc """
  An `:approve` callback for `ExAgent.run/3` that asks `:model` whether a tool
  call follows `:policy`.

  The policy must be valid UTF-8 and contain a non-whitespace character.

  Options: `:model` and `:policy` (required); `:model_settings`; `:escalate`, a
  `fn tool_call -> :approve | :deny end` used for ASK verdicts and reviewer
  failures (default: deny); `:timeout`, the reviewer's deadline in milliseconds
  (default `20_000`), after which the call is escalated.
  Unknown or duplicate options raise `ArgumentError` when the callback is built.

  The reviewer receives the complete JSON object, up to 8,192 encoded bytes.
  If the arguments exceed that limit or cannot be represented as a JSON
  object, the original call goes directly to `:escalate` (default: deny).
  The `:approval` verdict event reports `:error` when review is unavailable.

  During a run with an `ExAgent.Fixture`, the review records and replays through
  that fixture. A replay miss or a `:live_model_denied` review is not escalated:
  it fails the run with
  `{:tool_approval_failed, tool_name, {:exit, {:model_request_failed, %ExAgent.RequestError{provider: :fixture}}}}`.

  The `:approve` callback receives only the tool call, not the run, so each
  review is a separate run: its usage is not added to the run's usage, limits
  or cost. The review and any escalation happen inside the tool call and count
  toward that tool's timeout (`:tool_timeout` by default); keep `:escalate`
  quick, or give the reviewed tools a longer `timeout`.
  """
  @spec approver(keyword()) :: (ExAgent.Message.Part.ToolCall.t() -> :approve | :deny)
  def approver(opts) do
    label = "Judge.approver"
    keys = [:model, :policy, :model_settings, :escalate, :timeout]
    ExAgent.Options.validate!(opts, label, keys, [:model, :policy])

    {model, settings, policy} = reviewer_options!(opts, :policy, label)
    escalate = Keyword.get(opts, :escalate)
    timeout = Keyword.get(opts, :timeout, 20_000)
    timeout? = is_integer(timeout) and timeout > 0
    ExAgent.Options.check!(timeout?, label, :timeout, "a positive integer")
    escalate? = is_nil(escalate) or is_function(escalate, 1)
    ExAgent.Options.check!(escalate?, label, :escalate, "a function of arity 1")

    reviewer = reviewer(model, settings, @approval_instructions)

    fn call ->
      case approval_verdict(call, reviewer, policy, timeout) do
        {:ok, "ALLOW", _} ->
          telemetry(:approval, :allow)
          :approve

        {:ok, "DENY", _} ->
          telemetry(:approval, :deny)
          :deny

        {:ok, "ASK", _} ->
          telemetry(:approval, :ask)
          escalate(escalate, call)

        # A replay miss or a live-model denial is not a reviewer outage: fail
        # the run (Permissions turns the exit into :tool_approval_failed).
        {:error, reason} when fixture_failure?(reason) ->
          telemetry(:approval, :error)
          exit(reason)

        {:error, _} ->
          telemetry(:approval, :error)
          escalate(escalate, call)
      end
    end
  end

  defp approval_verdict(call, reviewer, policy, timeout) do
    with {:ok, args} <- approval_args(call),
         {:ok, json} <- Jason.encode(args),
         true <- byte_size(json) <= @max_approval_args_bytes do
      prompt =
        "Policy:\n#{policy}\n\nTool call:\nname: #{call.tool_name}\narguments:\n" <>
          "<arguments>\n#{json}\n</arguments>"

      deadline = System.monotonic_time(:millisecond) + timeout
      verdict(nil, reviewer, prompt, ~w(ALLOW DENY ASK), deadline: deadline)
    else
      _ -> {:error, :unreviewable_arguments}
    end
  end

  defp approval_args(call) do
    case ExAgent.Message.Part.ToolCall.args_as_map(call) do
      :empty -> {:ok, %{}}
      {:ok, map} -> ExAgent.Tool.JSON.normalize(map)
      error -> error
    end
  end

  @doc false
  # Ask for a one-line verdict; returns the label and the rest of the reply as
  # the reason. A reply in another format is asked again once.
  def verdict(ctx, reviewer, prompt, labels, run_opts \\ []),
    do: ctx |> review(reviewer, prompt, labels, run_opts) |> elem(0)

  @doc false
  # `{verdict, runs}`: the verdict and each review's result or `RunError`, in
  # order, for the usage they report.
  def review(ctx, reviewer, prompt, labels, run_opts \\ []) do
    {reasoning, run_opts} = Keyword.pop(run_opts, :reasoning, false)
    {retry_format?, run_opts} = Keyword.pop(run_opts, :retry_format, true)

    reminder =
      if reasoning,
        do: "\n\nEnd your reply with VERDICT: PASS or VERDICT: FAIL on its own line.",
        else: format_reminder(labels)

    case reviewed(ctx, reviewer, prompt, run_opts) do
      {{:ok, first}, runs} ->
        case parse_review(first, labels, reasoning) do
          {:error, :invalid_verdict} when retry_format? ->
            reviewer = %{reviewer | model: first.model}

            case reviewed(ctx, reviewer, prompt <> reminder, run_opts) do
              {{:ok, second}, more} -> {parse_review(second, labels, reasoning), runs ++ more}
              {error, more} -> {error, runs ++ more}
            end

          verdict ->
            {verdict, runs}
        end

      {error, runs} ->
        {error, runs}
    end
  end

  defp reviewed(ctx, reviewer, prompt, run_opts) do
    case run_review(ctx, reviewer, prompt, run_opts) do
      {:ok, result} -> {{:ok, result}, [result]}
      {:error, %ExAgent.RunError{reason: reason} = error} -> {{:error, reason}, [error]}
      {:error, reason} -> {{:error, reason}, []}
    end
  end

  defp parse_review(%{output: output}, labels, false) when is_binary(output),
    do: parse(output, labels)

  # The last non-empty line holds the verdict. Markdown emphasis, a heading or
  # quote marker, the case of "verdict" and of the label, and a closing period
  # are tolerated; any other text on that line is not a verdict.
  defp parse_review(%{output: output}, labels, true) when is_binary(output) do
    {line, reason} = output |> String.trim() |> String.split("\n") |> List.pop_at(-1)

    with [_, word] <-
           Regex.run(~r/\A[\s*_`#>]*verdict\s*[:\-]\s*[*_`]*([A-Za-z]+)[*_`]*[\s.!]*\z/i, line),
         label = String.upcase(word),
         true <- label in labels do
      {:ok, label, reason |> Enum.join("\n") |> String.trim() |> shorten(2048)}
    else
      _ -> {:error, :invalid_verdict}
    end
  end

  defp parse_review(_, _, _), do: {:error, :invalid_verdict}

  defp format_reminder(labels) do
    "\n\nYour previous reply did not follow the format. Reply with one line " <>
      "that starts with exactly one of: #{Enum.join(labels, ", ")}."
  end

  defp run_review(
         %{execution_scope: %ExecutionScope{} = scope, continuation: writer},
         reviewer,
         prompt,
         opts
       )
       when not is_nil(writer) do
    with {:ok, opts} <- ExecutionScope.independent_model_options(scope, opts) do
      ExAgent.run(ExecutionScope.inherit_model_admission(scope, reviewer), prompt, opts)
    end
  end

  defp run_review(%{execution_scope: %ExecutionScope{}} = ctx, reviewer, prompt, opts),
    do: ExAgent.run_child(ctx, reviewer, prompt, opts)

  defp run_review(_ctx, reviewer, prompt, opts), do: ExAgent.run(reviewer, prompt, opts)

  @doc false
  # The reply must start with a label (optionally after markdown or a
  # "Verdict:"-style prefix) that ends at a space, end of text or `: . , — *`.
  # "Pass-fail", "pass/fail", "Allow?" and "FAILED" are not verdicts.
  # Output verdicts also allow a closing Markdown backtick or underscores.
  def parse(output, labels) do
    pattern =
      ~r/\A[\s*_`#>]*(?:(?:verdict|result|decision|answer)\s*[:\-]\s*[*_`]*)?([A-Za-z]+)(`|__?)?(?=\z|[\s:.,—*])[\s*_`:.,—\-]*(.*)\z/is

    with [_, word, closing, reason] <- Regex.run(pattern, String.trim(output)),
         word = String.upcase(word),
         true <- word in labels,
         true <- closing == "" or word in ~w(PASS FAIL) do
      {:ok, word, reason |> String.trim() |> shorten(2_048)}
    else
      _ -> {:error, :invalid_verdict}
    end
  end

  # Include the admission and accounting errors from ExecutionScope and UsageLimits.
  defp run_limit?(reason)
       when reason in [
              :deadline_exceeded,
              :rate_limiter_unavailable,
              :spend_budget_unavailable,
              :execution_scope_closed,
              :cancelled,
              :continuation_child_descriptor_required,
              :cost_estimator_required,
              :cost_unknown,
              :invalid_cost_estimate
            ],
       do: true

  defp run_limit?({reason, _, _})
       when reason in [:usage_limit_exceeded, :accounting_unavailable, :rate_limited],
       do: true

  defp run_limit?({reason, _})
       when reason in [
              :concurrency_limit_exceeded,
              :cost_estimation_failed,
              :spend_budget_exceeded
            ],
       do: true

  defp run_limit?({:rate_limiter_migration_required, 1}), do: true

  defp run_limit?(_reason), do: false

  defp reviewer(model, settings, instructions),
    do: ExAgent.new(model: model, instructions: instructions, model_settings: settings)

  defp escalate(nil, _call), do: :deny

  defp escalate(fun, call) do
    if fun.(call) == :approve, do: :approve, else: :deny
  end

  # The option list can contain a model credential or a private review policy,
  # so errors name keys only (ExAgent.Options).
  @doc false
  # Options already validated, with `:model` and `text_key` required.
  def reviewer_options!(opts, text_key, caller) do
    text = Keyword.fetch!(opts, text_key)
    text? = is_binary(text) and String.valid?(text) and String.trim_leading(text) != ""
    ExAgent.Options.check!(text?, caller, text_key, "a non-blank UTF-8 string")
    {Keyword.fetch!(opts, :model), Keyword.get(opts, :model_settings, []), text}
  end

  defp shorten(text, max) when byte_size(text) <= max, do: text

  defp shorten(text, max),
    do: OutputLimit.shorten(text, OutputLimit.new(max_bytes: max), nil, "")

  defp telemetry(kind, verdict),
    do:
      ExAgent.Telemetry.execute([:judge, :verdict], %{count: 1}, %{kind: kind, verdict: verdict})
end
