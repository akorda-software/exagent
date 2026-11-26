defmodule ExAgent.Compaction do
  @moduledoc stability: :candidate
  @moduledoc """
  Behaviour for reducing the conversation context sent to a model.

  **Stability — Candidate.**

  A compactor takes the current request projection `[Message.t()]` and returns a
  compacted list, `{:no_change}`, `{:no_change, :protected_prefix}`, or an error. The built-in
  `ExAgent.Compaction.Summary` replaces older messages with an LLM-generated
  summary while keeping the most recent ones verbatim.

  Compaction is wired into a run as a capability built with `capability/2`. It
  acts in `c:ExAgent.Capability.before_model_request/3` and changes only the
  request's `:messages`: the authoritative history remains append-only and
  `new_messages` remains its real suffix. Compaction is opt-in and does not
  guarantee that pinned context fits a provider's context window.

      compaction =
        ExAgent.Compaction.capability(ExAgent.Compaction.Summary,
          threshold_tokens: 6000,
          summarize: &MyApp.summarize/2
        )

      ExAgent.new(model: model, capabilities: [compaction])

  ## Custom compactors

  `compact/3` receives the projection, the options given to `capability/2` and
  a context `%{deadline, params, run_id, step}`: the run's absolute monotonic
  deadline in milliseconds (or `nil`), the request's
  `ExAgent.ModelRequestParameters` (offered and output tools, native output
  schema), the run ID and the step. Its output must preserve the original
  instructions, the latest user request and complete, unmodified tool
  exchanges, and must not insert new System instructions; an invalid
  projection is treated as an error. The optional `validate/1` checks the
  options when the capability is built.

  ## Failures and telemetry

  A compaction error never fails the run: the request keeps the incoming
  projection. Every attempt emits `[:exagent, :compaction, :stop]` with
  measurements `%{duration, input_messages, output_messages, estimated_tokens_saved}` (`duration` in
  native units) and metadata `%{run_id, step, compactor, reason, status, error}`, where
  `reason` is `:before_model_request` or `:context_overflow`,
  `status` is `:compacted`, `:no_change` or `:error` and `error` is a projected
  class such as `%{type: "invalid_summary"}` (`nil` otherwise). Summary adds
  `skip_reason: :protected_prefix` when the prefix is the reason it kept the
  original projection. The metadata
  never contains messages or summaries. Stream cancellation is propagated.
  """

  alias ExAgent.Message

  @type messages :: [Message.t()]
  @type opts :: keyword()
  @type context :: %{
          deadline: integer() | nil,
          params: ExAgent.ModelRequestParameters.t(),
          run_id: String.t() | nil,
          step: non_neg_integer()
        }

  @callback compact(messages(), opts(), context()) ::
              {:ok, messages()}
              | {:no_change}
              | {:no_change, :protected_prefix}
              | {:error, term()}

  @doc "Optional: check the options at construction. Return `:ok` or `{:error, reason}`, or raise `ArgumentError`."
  @callback validate(opts()) :: :ok | {:error, term()}

  @optional_callbacks validate: 1

  @doc """
  Build the capability that compacts each request with `compactor`.

  `compactor` must be a loaded module implementing `c:compact/3`, and `opts`
  a keyword list, checked by the compactor's `c:validate/1` when it exports
  one (`ExAgent.Compaction.Summary` does). Invalid values raise
  `ArgumentError` before any run.
  """
  @spec capability(module(), opts()) :: ExAgent.Capability.t()
  def capability(compactor, opts \\ []) do
    label = "Compaction.capability"

    ExAgent.Options.check!(
      is_atom(compactor) and Code.ensure_loaded?(compactor) and
        function_exported?(compactor, :compact, 3),
      label,
      :compactor,
      "a loaded module implementing ExAgent.Compaction.compact/3"
    )

    ExAgent.Options.check!(Keyword.keyword?(opts), label, :opts, "a keyword list")

    if function_exported?(compactor, :validate, 1) do
      ExAgent.Options.check!(
        compactor.validate(opts) == :ok,
        label,
        :opts,
        "options accepted by #{inspect(compactor)}.validate/1"
      )
    end

    struct(ExAgent.Compaction.Capability, compactor: compactor, opts: opts)
  end

  @doc """
  A rough context estimate using content bytes / 4 plus message/part overhead.

  Includes instructions, text, thinking/signatures, tool names, arguments,
  returns and retries. It can under- or over-estimate model tokens, especially
  for different tokenizers, languages and multimodal content; it is not a usage
  or billing counter. The built-in capability also includes advertised tool
  definitions and the native output schema when using this default estimate.
  Supply `:token_counter` for a model-specific estimate.
  """
  @spec estimate_tokens(messages()) :: non_neg_integer()
  def estimate_tokens(messages), do: ExAgent.Compaction.Estimate.messages(messages)
end

defmodule ExAgent.Compaction.Summary do
  @moduledoc stability: :candidate
  @moduledoc """
  A compactor that summarizes older messages and keeps a recent window verbatim.

  **Stability — Candidate.**

  When the history exceeds `:threshold_tokens` (estimated via
  `ExAgent.Compaction.estimate_tokens/1` by default), the caller's `:summarize`
  function can replace messages older than the last `:keep_recent`. The recent
  window expands to keep calls with their results and retries. With an integer
  window, older completed exchanges within the current run are also eligible.

  A group carrying both instructions and conversation stays intact. A mixed
  group before the active user request bounds how far back the summary can
  reach. A mixed group after it bounds how far forward it can reach. This
  keeps an earlier prompt with system instructions ahead of later updates.

  The summary is ordinary user-level context inserted before the active user
  request, never a new System instruction. Pinned messages may exceed the target
  window, and a summary is not guaranteed to reduce the model-specific token count.
  Context without an identifiable user request is left unchanged.

  ## Options

    * `:threshold_tokens` — non-negative threshold (default `4000`); compact once
      the estimate exceeds it.
    * `:keep_recent` — a non-negative number of trailing messages (default `6`),
      or `{:turns, n}` to keep the last `n` user turns verbatim (`n >= 1`).
      A turn begins at a request containing a user part and includes all
      subsequent messages up to the next such request. For example,
      `{:turns, 1}` keeps every tool exchange in the active turn. If there
      are fewer than `n` turns, the whole input is kept. Turn counting sees
      the incoming projection. Place compaction before capabilities that
      add synthetic user messages. An integer of zero still retains
      instructions and the active user request.
    * `:summarize` — a function of the old messages, optionally taking the
      effective run deadline as its second argument. The deadline is an absolute
      monotonic millisecond timestamp on this node, or `nil` when the run has
      no deadline (`ctx.deadline` of `compact/3`). Required to compact; if
      absent, the projection is left untouched. Return valid UTF-8 text with
      at least one non-whitespace character, `{:no_change}` or `{:error, reason}`.
      Blank or invalid text returns `{:error, :invalid_summary}`.
    * `:token_counter` — `(messages -> non_neg_integer())`, default
      `ExAgent.Compaction.estimate_tokens/1`.
    * `:memo` — an `ExAgent.Compaction.Memo` process (pid or registered name).
      Recommended for long conversations; see "Reusing summaries".
    * `:preserve_signed_prefix` — when true, summarize only groups after the
      last provider-protected exchange, using the same boundary as
      `ExAgent.Compaction.ClearToolResults`. Defaults to true when the model
      profile declares `reasoning_binding: :prefix` and false otherwise.
      Setting it to false can cause the adapter to retire signed reasoning.

  `:summarize` may perform external IO. The callback's model requests, tokens and
  costs are not automatically observable or charged to this run by this API.
  Under an `ExAgent.Fixture`, a run the callback starts with `ExAgent.run/3`
  records and replays through the calling run's fixture.
  Repeated model requests can invoke it repeatedly; applications must not treat
  compaction as an exactly-once side effect.

  ## Reusing summaries

  The canonical history stays append-only, so without `:memo` every model request
  above the threshold summarizes again: one extra model call per step, and a new
  prefix that defeats provider prompt caching.

  With `:memo`, the last summary of each conversation is kept with the positions
  and a digest of the exact messages it replaced. When they are still the first
  replaceable messages, unchanged and at the same positions, later requests
  reuse the summary and send the other messages verbatim. If that projection
  exceeds the threshold and more messages are eligible, `:summarize` receives
  the previous summary followed by the newly replaceable messages.
  If an earlier message becomes replaceable (for example, the previous user
  prompt in a tool-heavy turn), the summarizer receives all eligible original
  messages in chronological order. Editing a covered message also rebuilds
  the summary. Changing the summarizer
  alone can reuse it, so switch to a fresh memo when the summarization
  instructions, language or model change. Memo failures fall back to an ordinary summary.

  Used as a run capability, Summary caps each memo wait at the remaining
  run deadline and checks the deadline before calling `:summarize`. A callback
  already running can finish after the deadline. Give any model or service it
  calls its own timeout.

  ## Wiring

  Build the capability with `ExAgent.Compaction.capability/2`, which validates
  the options above. Supply a trusted, explicitly configured `model` and
  `summarizer_agent`; ReqLLM credentials and tool/stream qualification belong
  to those instances.

      compaction =
        ExAgent.Compaction.capability(ExAgent.Compaction.Summary,
          threshold_tokens: 6000,
          keep_recent: 8,
          summarize: fn old, deadline ->
            case ExAgent.run(summarizer_agent, summarize_prompt(old), deadline: deadline) do
              {:ok, %{output: text}} -> text
              {:error, reason} -> {:error, reason}
            end
          end
        )

      ExAgent.new(model: model, capabilities: [compaction])

  A failing `:summarize` leaves the projection unchanged and is reported by
  `[:exagent, :compaction, :stop]` with `status: :error`.
  """

  @behaviour ExAgent.Compaction

  alias ExAgent.{Compaction, Options}
  alias ExAgent.Compaction.Projection

  @options [
    :threshold_tokens,
    :keep_recent,
    :summarize,
    :token_counter,
    :memo,
    :preserve_signed_prefix
  ]

  @doc """
  Check the options documented above; `:summarize` is required. Unknown,
  duplicate or missing options and invalid values raise `ArgumentError`.
  """
  @impl true
  def validate(opts) do
    label = "Compaction.Summary"
    opts = Options.validate!(opts, label, @options, [:summarize])
    summarize = opts[:summarize]
    summarize? = is_function(summarize, 1) or is_function(summarize, 2)
    Options.check!(summarize?, label, :summarize, "a function of arity 1 or 2")
    threshold = Keyword.get(opts, :threshold_tokens, 4000)
    threshold? = is_integer(threshold) and threshold >= 0
    Options.check!(threshold?, label, :threshold_tokens, "a non-negative integer")

    Options.check!(
      valid_keep_recent?(Keyword.get(opts, :keep_recent, 6)),
      label,
      :keep_recent,
      "a non-negative integer or {:turns, n} with n >= 1"
    )

    counter? = is_nil(opts[:token_counter]) or is_function(opts[:token_counter], 1)
    Options.check!(counter?, label, :token_counter, "a function of arity 1")

    Options.check!(
      is_boolean(Keyword.get(opts, :preserve_signed_prefix, false)),
      label,
      :preserve_signed_prefix,
      "a boolean"
    )

    memo = "an ExAgent.Compaction.Memo pid or registered name"
    Options.check!(valid_memo?(opts[:memo]), label, :memo, memo)
    :ok
  end

  @doc """
  Compact a projection with the configured summarizer. A two-argument
  summarizer receives `ctx.deadline` (`nil` without one).
  """
  @impl true
  def compact(messages, opts, ctx) do
    deadline = Map.get(ctx, :deadline)
    threshold = opts[:threshold_tokens] || 4000
    keep = opts[:keep_recent] || 6
    summarize = opts[:summarize]
    counter = opts[:token_counter] || (&Compaction.estimate_tokens/1)

    cond do
      is_nil(summarize) ->
        {:no_change}

      not (is_function(summarize, 1) or is_function(summarize, 2)) or not is_function(counter, 1) or
        not is_integer(threshold) or threshold < 0 or not valid_keep_recent?(keep) ->
        {:error, :invalid_compaction_options}

      not valid_memo?(opts[:memo]) ->
        {:error, :invalid_compaction_options}

      true ->
        preserve? = Keyword.get_lazy(opts, :preserve_signed_prefix, fn -> prefix_bound?(ctx) end)
        pin_user_run = Map.get(ctx, :pin_user_run)

        with {:ok, {_, old_indices} = window} <-
               Projection.summary_window(messages, keep, preserve?, pin_user_run) do
          estimate = counter.(messages)

          cond do
            not is_integer(estimate) or estimate < 0 ->
              {:error, :invalid_token_estimate}

            estimate <= threshold ->
              {:no_change}

            old_indices == [] ->
              skipped(messages, keep, preserve?, pin_user_run)

            is_nil(opts[:memo]) ->
              {old, retained} = split(messages, window)

              with {:ok, _text, candidate} <-
                     summarize(old, retained, messages, summarize, deadline),
                   do: {:ok, candidate}

            true ->
              memoized(
                messages,
                window,
                opts[:memo],
                threshold,
                counter,
                summarize,
                deadline
              )
          end
        end
    end
  rescue
    error -> {:error, {:compaction_failed, error}}
  catch
    :throw, :exagent_stream_cancelled -> throw(:exagent_stream_cancelled)
    kind, reason -> {:error, {:compaction_failed, {kind, reason}}}
  end

  defp skipped(messages, keep, true, pin_user_run) do
    case Projection.summary_window(messages, keep, false, pin_user_run) do
      {:ok, {_, [_ | _]}} -> {:no_change, :protected_prefix}
      _ -> {:no_change}
    end
  end

  defp skipped(_, _, false, _), do: {:no_change}

  defp prefix_bound?(%{model: %_{} = model}),
    do: match?(%{reasoning_binding: :prefix}, ExAgent.Model.profile(model))

  defp prefix_bound?(_), do: false

  defp valid_keep_recent?({:turns, n}), do: is_integer(n) and n > 0
  defp valid_keep_recent?(n), do: is_integer(n) and n >= 0

  defp valid_memo?(memo),
    do:
      is_nil(memo) or is_pid(memo) or is_atom(memo) or match?({:global, _}, memo) or
        match?({:via, _, _}, memo)

  defp memoized(
         messages,
         {prefix_length, old_indices} = window,
         memo,
         threshold,
         counter,
         summarize,
         deadline
       ) do
    key = digest(hd(messages))

    case Compaction.Memo.fetch(memo, key, deadline) do
      %{indices: [_ | _] = covered_indices, digest: covered, summary: text}
      when is_binary(text) ->
        # A newly replaceable user prompt may precede a result already in the
        # summary. Appending that prompt would reverse their chronology.
        with true <- nonblank?(text),
             {:ok, newer_indices} <- drop_covered_prefix(old_indices, covered_indices),
             {replaced, rest} = split(messages, {prefix_length, covered_indices}),
             true <- digest(replaced) == covered do
          reuse(messages, rest, text, newer_indices, threshold, counter, fn ->
            indexed = List.to_tuple(messages)
            newer = Enum.map(newer_indices, &elem(indexed, &1))
            previous = Projection.insert_summary([], text)
            remember(messages, window, memo, key, summarize, previous ++ newer, deadline)
          end)
        else
          _ -> remember(messages, window, memo, key, summarize, nil, deadline)
        end

      _ ->
        remember(messages, window, memo, key, summarize, nil, deadline)
    end
  end

  defp drop_covered_prefix(indices, []), do: {:ok, indices}

  defp drop_covered_prefix([index | indices], [index | covered]),
    do: drop_covered_prefix(indices, covered)

  defp drop_covered_prefix(_, _), do: :error

  # The stored summary covers earlier replaceable messages; the rest is sent
  # verbatim until that projection exceeds the threshold again.
  defp reuse(messages, rest, text, newer_indices, threshold, counter, merge) do
    candidate = insert_summary(rest, text)
    estimate = counter.(candidate)

    cond do
      not is_integer(estimate) or estimate < 0 ->
        {:error, :invalid_token_estimate}

      estimate <= threshold or newer_indices == [] ->
        with :ok <- Projection.validate(messages, candidate), do: {:ok, candidate}

      true ->
        merge.()
    end
  end

  defp remember(messages, {_, old_indices} = window, memo, key, summarize, input, deadline) do
    {old, retained} = split(messages, window)

    with {:ok, text, candidate} <-
           summarize(input || old, retained, messages, summarize, deadline) do
      Compaction.Memo.store(
        memo,
        key,
        %{
          indices: old_indices,
          digest: digest(old),
          summary: ExAgent.Retention.detach_binary(text)
        },
        deadline
      )

      {:ok, candidate}
    end
  end

  defp split(messages, {prefix_length, indices}) do
    {prefix, window} = Enum.split(messages, prefix_length)
    set = MapSet.new(indices)

    {old, retained} =
      window
      |> Enum.with_index(prefix_length)
      |> Enum.split_with(fn {_message, index} -> MapSet.member?(set, index) end)

    {Enum.map(old, &elem(&1, 0)), {prefix, Enum.map(retained, &elem(&1, 0))}}
  end

  defp insert_summary({prefix, rest}, text), do: prefix ++ Projection.insert_summary(rest, text)

  defp digest(term),
    do: :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic]))

  defp summarize(old, retained, original, summarize, deadline) do
    result =
      cond do
        ExAgent.ExecutionScope.remaining_timeout(deadline, :infinity) == 0 ->
          {:error, :deadline_exceeded}

        is_function(summarize, 2) ->
          summarize.(old, deadline)

        true ->
          summarize.(old)
      end

    case result do
      text when is_binary(text) ->
        if String.valid?(text) and nonblank?(text) do
          candidate = insert_summary(retained, text)
          with :ok <- Projection.validate(original, candidate), do: {:ok, text, candidate}
        else
          {:error, :invalid_summary}
        end

      {:no_change} ->
        {:no_change}

      {:error, _} = error ->
        error

      _ ->
        {:error, :invalid_summary}
    end
  end

  defp nonblank?(text), do: String.trim_leading(text) != ""
end

defmodule ExAgent.Compaction.Capability do
  @moduledoc false
  # Built only by ExAgent.Compaction.capability/2. It compacts the request
  # projection, which may already carry an earlier capability's redaction, and
  # never the history. A failure keeps the incoming projection and is visible
  # in [:exagent, :compaction, :stop]; stream cancellation is propagated.

  use ExAgent.Capability

  alias ExAgent.Compaction.{Estimate, Projection}
  alias ExAgent.ModelRequestParameters
  alias ExAgent.Observability.OpenTelemetry, as: Observability

  defstruct [:compactor, :opts]

  @type t :: %__MODULE__{compactor: module(), opts: keyword()}

  @impl true
  def before_model_request(%__MODULE__{} = capability, req, ctx) do
    {request, _saving} = project(capability, req, ctx, :before_model_request)
    {:ok, request}
  end

  @doc false
  def project(%__MODULE__{compactor: mod, opts: opts}, req, ctx, reason) do
    source = req.messages
    start = System.monotonic_time()

    params = %ModelRequestParameters{
      function_tools: req.tools,
      output_tools: req.output.tools,
      output_mode: req.output.mode,
      output_object: req.output.object,
      final_step: req.final_step,
      deadline: ctx.deadline
    }

    context = %{deadline: ctx.deadline, params: params, run_id: ctx.run_id, step: req.step}

    # A Plan reminder may be the last user part of a projection. The current
    # turn still holds the active input and any attempt-local memory data.
    context =
      if mod == ExAgent.Compaction.Summary,
        do: Map.merge(context, %{pin_user_run: ctx.run_id, model: req.model}),
        else: context

    observed =
      Observability.around(
        ctx.observability,
        :compaction,
        Observability.ids(ctx),
        ctx.trace_context,
        fn operation ->
          # A summarizer that runs a model with ExAgent.run/3 uses this run's fixture.
          result =
            ExAgent.Fixture.with_ambient(scope_fixture(ctx), fn ->
              with {:ok, prefix, editable, tail} <- editable_messages(req, ctx.run_id, reason),
                   {:ok, projected} <-
                     protected_compact(
                       mod,
                       editable,
                       counter_options(mod, opts || [], params),
                       context
                     ) do
                if reason != :context_overflow or
                     active_users(editable, ctx.run_id) === active_users(projected, ctx.run_id),
                   do: {:ok, prefix ++ projected ++ tail},
                   else: {:no_change}
              end
            end)

          saving = estimated_saving(result, source)

          Observability.attributes(operation, %{
            "exagent.compaction.changed" => match?({:ok, _}, result),
            "exagent.compaction.reason" => Atom.to_string(reason),
            "exagent.compaction.estimated_tokens_saved" => saving,
            "exagent.compaction.input_messages" => length(source),
            "exagent.compaction.output_messages" => length(elem_messages(result, source))
          })

          case result do
            {:ok, compacted} -> {:ok, compacted, saving}
            other -> other
          end
        end
      )

    {status, error, messages, saving, extra} =
      case observed do
        {:ok, compacted, saving} ->
          {:compacted, nil, compacted, saving, %{}}

        {:no_change} ->
          {:no_change, nil, source, 0, %{}}

        {:no_change, :protected_prefix} ->
          {:no_change, nil, source, 0, %{skip_reason: :protected_prefix}}

        {:error, reason} ->
          {:error, ExAgent.ErrorProjection.diagnostic(reason), source, 0, %{}}
      end

    ExAgent.Telemetry.execute(
      [:compaction, :stop],
      %{
        duration: System.monotonic_time() - start,
        input_messages: length(source),
        output_messages: length(messages),
        estimated_tokens_saved: saving
      },
      Map.merge(extra, %{
        agent: ctx.agent_name,
        run_id: ctx.run_id,
        step: req.step,
        compactor: mod,
        reason: reason,
        status: status,
        error: error
      })
    )

    {%{req | messages: messages}, saving}
  end

  defp scope_fixture(%{execution_scope: %ExAgent.ExecutionScope{fixture: fixture}}), do: fixture
  defp scope_fixture(_ctx), do: nil

  defp elem_messages({:ok, compacted}, _source), do: compacted
  defp elem_messages(_result, source), do: source

  # A retry sees the final sent projection, including any Plan reminder or
  # final-step notice. Same-run user messages are canonical steering batches.
  # A projection-only user notice can be detached only at the very end.
  defp editable_messages(req, run_id, :context_overflow) do
    projected = active_users(req.messages, run_id)

    with [first | _] <- projected,
         true <-
           Enum.map(projected, & &1.timestamp) ===
             Enum.map(active_users(req.history, run_id), & &1.timestamp),
         {prefix, [_ | rest]} = Enum.split_while(req.messages, &(&1 !== first)),
         {exchange, tail} = Enum.split_while(rest, &(not user?(&1) or &1.run_id == run_id)),
         true <- Enum.all?(tail, &user_notice?/1),
         {:ok, groups} <- Projection.groups(prefix ++ [first | exchange]) do
      {editable, signed} = groups |> Enum.reverse() |> Projection.unsigned_suffix()

      {:ok, signed |> Enum.reverse() |> List.flatten(),
       editable |> Enum.reverse() |> List.flatten(), tail}
    else
      _ -> {:no_change}
    end
  end

  defp editable_messages(req, _, _), do: {:ok, [], req.messages, []}

  defp active_users(messages, id), do: Enum.filter(messages, &(user?(&1) and &1.run_id == id))

  defp user_notice?(%ExAgent.Message.Request{parts: parts}),
    do: Enum.all?(parts, &is_struct(&1, ExAgent.Message.Part.User))

  defp user_notice?(_), do: false

  defp user?(%ExAgent.Message.Request{parts: parts}),
    do: Enum.any?(parts, &ExAgent.Message.Part.turn_input?/1)

  defp user?(_), do: false

  defp estimated_saving({:ok, compacted}, source),
    do: max(0, Estimate.messages(source) - Estimate.messages(compacted))

  defp estimated_saving(_, _), do: 0

  # Every output, also a custom compactor's, must be a valid projection of
  # its input; an identical result is no change.
  defp protected_compact(mod, source, opts, context) do
    with {:ok, _groups} <- Projection.groups(source),
         {:ok, compacted} <- mod.compact(source, opts, context),
         :ok <- valid_output(mod, source, compacted) do
      if compacted == source, do: {:no_change}, else: {:ok, compacted}
    else
      {:no_change} -> {:no_change}
      {:no_change, :protected_prefix} = skip -> skip
      {:error, _} = error -> error
      _ -> {:error, :invalid_compaction_result}
    end
  rescue
    error -> {:error, {:compaction_failed, error}}
  catch
    :throw, :exagent_stream_cancelled -> throw(:exagent_stream_cancelled)
    kind, reason -> {:error, {:compaction_failed, {kind, reason}}}
  end

  # Summary validates every candidate projection it returns (memo hits too).
  defp valid_output(ExAgent.Compaction.Summary, _source, compacted) when is_list(compacted),
    do: :ok

  # This built-in constructs its projection from complete source groups and
  # changes only eligible ToolReturn.content fields. Custom compactors still
  # have to match retained tool groups exactly.
  defp valid_output(ExAgent.Compaction.ClearToolResults, _source, compacted)
       when is_list(compacted) do
    case Jason.encode_to_iodata(compacted, maps: :strict) do
      {:ok, _} -> :ok
      _ -> {:error, :invalid_compaction_projection}
    end
  end

  defp valid_output(_mod, source, compacted) when is_list(compacted),
    do: Projection.validate(source, compacted)

  defp valid_output(_mod, _source, _compacted), do: {:error, :invalid_compaction_result}

  defp counter_options(ExAgent.Compaction.Summary, opts, params) do
    if opts[:token_counter] do
      opts
    else
      overhead = Estimate.request_parameters(params)
      Keyword.put(opts, :token_counter, &(ExAgent.Compaction.estimate_tokens(&1) + overhead))
    end
  end

  defp counter_options(_mod, opts, _params), do: opts
end
