defmodule ExAgent.Tool.Advisor do
  @moduledoc stability: :candidate
  @moduledoc """
  A tool that lets the agent consult a stronger (or different) model mid-task.

  **Stability — Candidate.**

  A fast, cheap model can run the loop and ask for advice only when it is stuck,
  planning or about to take a risky step. The advisor receives a bounded text
  transcript of the conversation so far (the latest user message and the most
  recent entries) plus the agent's question, and answers in text. It has no tools and
  never acts.

      advisor = ExAgent.Tool.Advisor.new(model: strong_model, max_uses: 3)

      ExAgent.new(model: fast_model, tools: [advisor | tools])

  If the advisor fails, the agent receives a note saying so as a `:tool_error`
  result and continues on its own; the run's own limits still stop it at the
  next check.

  The transcript is plain text, so the advisor may use any provider: it never
  receives the executor's provider replay data such as signed reasoning. Inside
  a run the advisor runs through `ExAgent.run_child/4`, so its usage counts
  toward the run's usage, limits and deadline. With a persisted continuation,
  it returns an unavailable note if the run or an ancestor has a model request,
  token, cost or model concurrency limit, even when capacity remains. To consult
  another model under those limits, use a continuation-aware delegation.
  Otherwise, the consultation runs separately under the scope's deadline and
  adds its reported usage to the tool result.

  Options for `new/1`:

    * `:model` (required) — the advisor model.
    * `:name` — tool name (default `"consult_advisor"`).
    * `:description` — tool description for the agent; the default says when to
      use it.
    * `:instructions` — the advisor's system prompt.
    * `:max_uses` — maximum consultations per user message (default `3`).
      Failed consultations count. Calls in one model response reserve places
      in order. If an earlier call has invalid arguments, a later call can
      receive a limit notice even though a place went unused. That notice
      counts toward the limit on subsequent steps of the same turn.
    * `:max_transcript_bytes` — transcript size (default `32_000`).
    * `:model_settings` — settings for the advisor model.
    * `:timeout` — how long one consultation may take, in milliseconds (default
      `120_000`). It bounds the advisor's run as a deadline (never extending the
      run's own), so a slow provider request ends in the "unavailable" note; the
      tool's timeout is set 5 seconds longer, replacing `:tool_timeout`.
  """

  alias ExAgent.Message.{Part, Request, Transcript}
  alias ExAgent.{ExecutionScope, Tool}

  @options [
    :model,
    :name,
    :description,
    :instructions,
    :max_uses,
    :max_transcript_bytes,
    :model_settings,
    :timeout
  ]

  @default_description "Ask a more capable advisor model for guidance. Use it when you are " <>
                         "stuck, before a long plan or a risky step, or when unsure your " <>
                         "answer is right. Ask one specific question; the advisor sees the " <>
                         "conversation so far but cannot use tools."

  @default_instructions """
  You advise an AI agent that is working on a task for a user. You see the
  conversation so far and the agent's question. Give concise, concrete guidance:
  the next steps, what to check, or what is wrong. Do not address the user.
  """

  @doc "Build the advisor tool. Raises `ArgumentError` for invalid options."
  @spec new(keyword()) :: Tool.t()
  def new(opts) do
    label = "Advisor"
    ExAgent.Options.validate!(opts, label, @options, [:model])
    model = Keyword.fetch!(opts, :model)
    name = Keyword.get(opts, :name, "consult_advisor")
    max_uses = Keyword.get(opts, :max_uses, 3)
    max_bytes = Keyword.get(opts, :max_transcript_bytes, 32_000)
    settings = Keyword.get(opts, :model_settings, [])
    instructions = Keyword.get(opts, :instructions, @default_instructions)
    timeout = Keyword.get(opts, :timeout, 120_000)

    uses? = is_integer(max_uses) and max_uses > 0
    ExAgent.Options.check!(uses?, label, :max_uses, "a positive integer")
    bytes? = is_integer(max_bytes) and max_bytes >= 1_024
    ExAgent.Options.check!(bytes?, label, :max_transcript_bytes, "an integer of at least 1024")
    timeout? = is_integer(timeout) and timeout > 0
    ExAgent.Options.check!(timeout?, label, :timeout, "a positive integer")

    agent = ExAgent.new(model: model, instructions: instructions, model_settings: settings)

    Tool.new(
      name: name,
      description: Keyword.get(opts, :description, @default_description),
      # A strong model reading a long transcript can outlast `:tool_timeout`.
      timeout: timeout + 5_000,
      parameters_json_schema: %{
        "type" => "object",
        "properties" => %{
          "question" => %{"type" => "string", "description" => "What you want advice on."}
        },
        "required" => ["question"],
        "additionalProperties" => false
      },
      call:
        Tool.JSON.with_string_keys(fn ctx, %{"question" => question} ->
          messages = ctx.messages || []

          if uses(messages, name) + earlier_in_batch(messages, name, ctx.tool_call_id) >= max_uses do
            "The advisor limit for this task (#{max_uses}) is reached. Continue on your own."
          else
            prompt =
              "Conversation so far (may be shortened):\n<conversation>\n" <>
                Transcript.render(messages, max_bytes) <>
                "\n</conversation>\n\nThe agent asks:\n" <> question

            deadline = System.monotonic_time(:millisecond) + timeout
            consult(ctx, agent, prompt, deadline: deadline)
          end
        end)
    )
  end

  defp consult(
         %{execution_scope: %ExAgent.ExecutionScope{}, continuation: nil} = ctx,
         agent,
         prompt,
         opts
       ) do
    case ExAgent.run_child(ctx, agent, prompt, opts) do
      # The shared ledger already holds the child's usage.
      {:ok, %{output: output}} -> {:ok, output}
      {:error, error} -> unavailable(error)
    end
  end

  defp consult(%{execution_scope: %ExAgent.ExecutionScope{} = scope}, agent, prompt, opts) do
    case ExAgent.ExecutionScope.independent_model_options(scope, opts) do
      {:ok, opts} ->
        consult_independently(
          ExecutionScope.inherit_model_admission(scope, agent),
          prompt,
          opts
        )

      {:error, reason} ->
        unavailable(reason)
    end
  end

  defp consult(_ctx, agent, prompt, opts), do: consult_independently(agent, prompt, opts)

  defp consult_independently(agent, prompt, opts) do
    case ExAgent.run(agent, prompt, opts) do
      {:ok, %{output: output, usage: usage}} ->
        {:ok, output, usage}

      # Count what the failed consultation used.
      {:error, %ExAgent.RunError{partial: %{usage: %ExAgent.Message.Usage{} = usage}} = error} ->
        {:tool_error, note} = unavailable(error)
        {:tool_error, note, usage}

      {:error, error} ->
        unavailable(error)
    end
  end

  # A tool error the agent sees, so it continues on its own. Run limits still
  # stop the run at its next check.
  defp unavailable(error),
    do: {:tool_error, "The advisor is unavailable (#{reason(error)}). Continue on your own."}

  defp reason(%ExAgent.RunError{reason: reason}),
    do: ExAgent.ErrorProjection.reason(reason) |> inspect(limit: 10)

  defp reason(other), do: inspect(other, limit: 10)

  # Advisor calls in the response being executed that come before this one:
  # parallel calls all see the same history.
  defp earlier_in_batch(messages, name, id) do
    case Enum.find(Enum.reverse(messages), &match?(%ExAgent.Message.Response{}, &1)) do
      %{parts: parts} when is_list(parts) ->
        parts
        |> Enum.filter(&match?(%Part.ToolCall{tool_name: ^name}, &1))
        |> Enum.take_while(&(&1.tool_call_id != id))
        |> length()

      _ ->
        0
    end
  end

  # Consultations since the latest user message; a failed one returns a note
  # with status :tool_error and counts too, so max_uses also bounds consultations
  # that failed after spending tokens.
  defp uses(messages, name) do
    messages
    |> Enum.reverse()
    |> Enum.take_while(fn
      %Request{parts: parts} when is_list(parts) ->
        not Enum.any?(parts, &Part.turn_input?/1)

      _ ->
        true
    end)
    |> Enum.flat_map(fn
      %Request{parts: parts} when is_list(parts) -> parts
      _ -> []
    end)
    |> Enum.count(
      &match?(
        %Part.ToolReturn{tool_name: ^name, status: status}
        when status in [:succeeded, :tool_error],
        &1
      )
    )
  end
end
