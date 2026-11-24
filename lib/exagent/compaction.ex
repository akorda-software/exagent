defmodule ExAgent.Compaction do
  @moduledoc """
  Behaviour for reducing the conversation context sent to a model.

  A compactor takes the current request projection `[Message.t()]` and returns a
  compacted list, `{:no_change}` (leave it alone), or an error. The built-in
  `ExAgent.Compaction.Summary` replaces older messages with an LLM-generated
  summary while keeping the most recent ones verbatim.

  Compaction is wired into a run as a **capability** (see
  `ExAgent.Compaction.Capability`) that fires on the `before_model_request`
  hook. It changes only `request_messages`: the authoritative history remains
  append-only and `new_messages` remains its real suffix. Compaction is opt-in and
  does not guarantee that pinned context fits a provider's context window.
  """

  alias ExAgent.Message

  @type messages :: [Message.t()]
  @type opts :: keyword()

  @callback compact(messages(), opts()) ::
              {:ok, messages()} | {:no_change} | {:error, term()}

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
  @moduledoc """
  A compactor that summarizes older messages and keeps a recent window verbatim.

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
      no deadline or the caller uses `compact/2` directly. Required to compact; if
      absent, the projection is left untouched. Return valid UTF-8 text with
      at least one non-whitespace character, `{:no_change}` or `{:error, reason}`.
      Blank or invalid text returns `{:error, :invalid_summary}`.
    * `:token_counter` — `(messages -> non_neg_integer())`, default
      `ExAgent.Compaction.estimate_tokens/1`.
    * `:memo` — an `ExAgent.Compaction.Memo` process (pid or registered name).
      Recommended for long conversations; see "Reusing summaries".

  `:summarize` may perform external IO. The callback's model requests, tokens and
  costs are not automatically observable or charged to this run by this API.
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

  Build the capability with `capability/1`, which validates the options above.
  Supply a trusted, explicitly configured `model` and `summarizer_agent`; ReqLLM
  credentials and tool/stream qualification belong to those instances.

      compaction =
        ExAgent.Compaction.Summary.capability(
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

  A hand-built `%ExAgent.Compaction.Capability{compactor: ExAgent.Compaction.Summary,
  opts: opts}` still works but is not validated: invalid options then leave the
  projection unchanged at run time, without an error.
  """

  @behaviour ExAgent.Compaction

  alias ExAgent.{Compaction, Options}
  alias ExAgent.Compaction.Projection

  @options [:threshold_tokens, :keep_recent, :summarize, :token_counter, :memo]

  @doc """
  Build a validated compaction capability that uses this compactor.

  Takes the options documented above; `:summarize` is required. Unknown,
  duplicate or missing options and invalid values raise `ArgumentError`.
  """
  @spec capability(keyword()) :: ExAgent.Compaction.Capability.t()
  def capability(opts) do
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
    memo = "an ExAgent.Compaction.Memo pid or registered name"
    Options.check!(valid_memo?(opts[:memo]), label, :memo, memo)
    struct(ExAgent.Compaction.Capability, compactor: __MODULE__, opts: opts)
  end

  @doc "Compact a history with the configured summarizer. A two-argument summarizer receives `nil` for the deadline."
  @impl true
  def compact(messages, opts), do: compact(messages, opts, nil)

  @doc false
  def compact(messages, opts, deadline) do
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
        with {:ok, {_, old_indices} = window} <- Projection.summary_window(messages, keep) do
          estimate = counter.(messages)

          cond do
            not is_integer(estimate) or estimate < 0 ->
              {:error, :invalid_token_estimate}

            old_indices == [] or estimate <= threshold ->
              {:no_change}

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
  @moduledoc """
  A capability that compacts only the projection sent by `before_model_request`.

  It accepts the current `request_messages` override, or the full authoritative
  history when no override exists, so it can compact growth within a run without
  undoing an earlier capability's redaction. It never changes `messages` or
  `first_new_message_index`. Errors, no-change and invalid projections leave the
  incoming state unchanged; stream cancellation is propagated.

  Custom compactors retain `compact/2`, but must preserve original instructions,
  the latest user request and complete, unmodified tool exchanges. They must not
  insert new System instructions. With the built-in Summary/default counter,
  advertised tool definitions and the native output schema also contribute
  to the rough estimate.
  A supplied `:token_counter` retains its one-argument interface and owns its
  entire estimate; capture tool definitions and the output schema when needed.

  Add it to an agent's `:capabilities`. For the built-in compactor, build it
  with `ExAgent.Compaction.Summary.capability/1`, which validates its options:

      ExAgent.Compaction.Summary.capability(
        threshold_tokens: 6000,
        keep_recent: 8,
        summarize: &my_summarize/1
      )

  A custom compactor uses the struct directly:

      %ExAgent.Compaction.Capability{compactor: MyApp.Compactor, opts: [...]}
  """

  use ExAgent.Capability

  defstruct [:compactor, :opts]

  @type t :: %__MODULE__{compactor: module(), opts: keyword()}

  @impl true
  def before_model_request(%__MODULE__{compactor: mod, opts: opts} = _cap, state) do
    source = state.request_messages || state.messages
    opts = counter_options(mod, opts || [], state)

    result =
      ExAgent.Observability.OpenTelemetry.around(
        Map.get(state, :observability),
        :compaction,
        ExAgent.Observability.OpenTelemetry.ids(state),
        Map.get(state, :trace_context),
        fn operation ->
          with {:ok, _groups} <- ExAgent.Compaction.Projection.groups(source),
               {:ok, compacted} <- compact(mod, source, opts, state) do
            ExAgent.Observability.OpenTelemetry.attributes(operation, %{
              "exagent.compaction.changed" => compacted != source,
              "exagent.compaction.input_messages" => length(source),
              "exagent.compaction.output_messages" => length(compacted)
            })

            {:ok, compacted}
          else
            {:no_change} ->
              ExAgent.Observability.OpenTelemetry.attributes(operation, %{
                "exagent.compaction.changed" => false
              })

              {:no_change}

            other ->
              other
          end
        end
      )

    with {:ok, compacted} <- result do
      %{state | request_messages: compacted}
    else
      _ -> state
    end
  rescue
    _ -> state
  catch
    :throw, :exagent_stream_cancelled -> throw(:exagent_stream_cancelled)
    _, _ -> state
  end

  # Summary validates new and merged projections before storing them, and
  # validates the entire current projection on every memo hit.
  defp compact(ExAgent.Compaction.Summary, source, opts, %{execution_scope: %{deadline: deadline}}),
       do: ExAgent.Compaction.Summary.compact(source, opts, deadline)

  defp compact(ExAgent.Compaction.Summary, source, opts, _state),
    do: ExAgent.Compaction.Summary.compact(source, opts)

  defp compact(mod, source, opts, _state) do
    with {:ok, compacted} <- mod.compact(source, opts),
         :ok <- ExAgent.Compaction.Projection.validate(source, compacted),
         do: {:ok, compacted}
  end

  defp counter_options(ExAgent.Compaction.Summary, opts, state) do
    if opts[:token_counter] do
      opts
    else
      overhead = ExAgent.Compaction.Estimate.request_parameters(Map.get(state, :params) || %{})
      Keyword.put(opts, :token_counter, &(ExAgent.Compaction.estimate_tokens(&1) + overhead))
    end
  end

  defp counter_options(_mod, opts, _state), do: opts
end
