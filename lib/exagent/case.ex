defmodule ExAgent.Case do
  @moduledoc stability: :stable
  @moduledoc """
  ExUnit assertions for deterministic agent tests.

  **Stability — Stable.**

  Use this module in a test case with the same options as `ExUnit.Case`, or
  import its helpers into an existing test module. See the
  [testing guide](testing.md#turn-a-production-failure-into-a-ci-case).
  """
  import ExUnit.Assertions, only: [assert: 1, assert: 2, flunk: 1]

  alias ExAgent.{Eval, Event, Options, Result, RunError}
  alias ExAgent.Eval.Accounting
  alias ExAgent.Models.Test, as: TestModel

  @type terminal ::
          Result.t()
          | RunError.t()
          | {:ok | :result, Result.t()}
          | {:error, RunError.t()}
  @type count :: {:complete | :partial, non_neg_integer()} | {:unknown, nil}
  @type cost :: {:estimated | :partial, non_neg_integer() | float()} | :unknown
  @type event :: Event.t() | {atom(), term()} | {:child, map(), {atom(), term()}}

  @doc "Use `ExUnit.Case` and import the agent helpers."
  defmacro __using__(opts) do
    quote do
      use ExUnit.Case, unquote(opts)
      import ExAgent.Case
    end
  end

  @doc "Encode a portable evaluation case. See `ExAgent.Eval.Case.to_map/1`."
  @spec to_map(Eval.Case.t()) :: {:ok, map()} | {:error, :invalid_case}
  defdelegate to_map(entry), to: Eval.Case

  @doc "Decode a portable evaluation case. See `ExAgent.Eval.Case.from_map/1`."
  @spec from_map(map()) ::
          {:ok, Eval.Case.t()} | {:error, :invalid_case | :unsupported_case_version}
  defdelegate from_map(doc), to: Eval.Case

  @doc """
  Build a deterministic TestModel with a nonempty script of requests.
  Use strings, tool-call batches, `ExAgent.Message.Response` structs or
  `ExAgent.Models.Test.stream/2` entries, as with `ExAgent.Models.Test`.
  """
  @spec test_model([TestModel.script_item()]) :: TestModel.t()
  def test_model(script) do
    Options.check!(
      match?([_ | _], script) and not List.improper?(script),
      "ExAgent.Case.test_model",
      :script,
      "a nonempty proper list"
    )

    %TestModel{script: script}
  end

  @stable_prefix_options [run_opts: [], runs: 2]
  @doc stability: :candidate, validated_options: {@stable_prefix_options, []}
  @doc """
  Assert that an agent with an `ExAgent.Models.Test` model sends stable
  request projections. Pass the agent or a zero-argument factory. `:runs`
  defaults to two fresh runs. `:run_opts` supplies options for each run.

  The first projection must match across runs. Consecutive requests must
  keep the same system parts, tools and output policy, and extend the exact
  history prefix. A mismatch reports the request and the affected section.
  The assertion covers the root ExAgent projection before provider encoding.
  Supply offline tools and hooks for the test.
  """
  @spec assert_stable_prefix(ExAgent.t() | (-> ExAgent.t()), ExAgent.prompt(), keyword()) ::
          :ok
  def assert_stable_prefix(agent_or_factory, prompt, opts \\ []) do
    label = "ExAgent.Case.assert_stable_prefix"
    opts = Options.validate!(opts, label, @stable_prefix_options)

    Options.check!(
      is_integer(opts[:runs]) and opts[:runs] >= 1,
      label,
      :runs,
      "a positive integer"
    )

    run_opts = opts[:run_opts] |> ExAgent.run_options!() |> ExAgent.Fixture.inherit()
    ExAgent.Testing.StablePrefix.assert(agent_or_factory, prompt, run_opts, opts[:runs])
  end

  @doc """
  Assert that the retained calls of this run include the named tool.

  Options are `:times` for an exact count, `:status` for a matching tool return,
  and `:args` for a predicate on the original arguments. See `ExAgent.Eval.tool_called/2`
  for how batches, omitted parts and retries affect the evidence.
  """
  @spec assert_tool_called(terminal(), String.t(), keyword()) :: :ok
  def assert_tool_called(terminal, name, opts \\ []) do
    Options.validate!(opts, "ExAgent.Case.assert_tool_called", [:times, :status, :args])
    {result, _} = observation(terminal)
    {score, _} = Eval.score_observation(Eval.tool_called(name, opts), %{result: result})
    assert score.passed == true, "tool #{inspect(name)}: #{score.reason}"
    :ok
  end

  @doc "Assert a successful terminal and compare its accepted output with `===`."
  @spec assert_output(terminal(), term()) :: :ok
  def assert_output(terminal, expected) do
    {result, error} = observation(terminal)
    assert is_nil(error) and result.status == :succeeded, "expected a successful run"
    assert result.output === expected
    :ok
  end

  @doc """
  Assert any of `:input`, `:output` and `:quality`. For token counts use
  `{:complete, count}`, `{:partial, subtotal}` or `{:unknown, nil}`.
  The optional quality string is the accounting marker, for example "normalized".
  Coverage follows `ExAgent.Eval.Report`, including interrupted attempts.
  """
  @spec assert_usage(terminal(), input: count(), output: count(), quality: String.t()) :: :ok
  def assert_usage(terminal, opts) do
    label = "ExAgent.Case.assert_usage"
    Options.validate!(opts, label, [:input, :output, :quality])
    Options.check!(opts != [], label, :checks, "at least one expectation")

    {result, error} = observation(terminal)
    counts = Accounting.counts(result, error)

    qualified = %{
      input: count(counts.token_coverage.input, counts.input_tokens),
      output: count(counts.token_coverage.output, counts.output_tokens),
      quality: Accounting.quality(result)
    }

    for {field, expected} <- opts do
      actual = Map.fetch!(qualified, field)

      assert actual === expected,
             "usage #{field}: expected #{inspect(expected)}, got #{inspect(actual)}"
    end

    :ok
  end

  @doc "Assert `{:estimated, cents}`, `{:partial, subtotal_cents}` or `:unknown`."
  @spec assert_cost(terminal(), cost()) :: :ok
  def assert_cost(terminal, expected) do
    {result, error} = observation(terminal)
    counts = Accounting.counts(result, error)

    actual =
      case {result.cost_status, counts.cost_cents, counts.known_cost_cents} do
        {:known, cents, _} when is_number(cents) -> {:estimated, cents}
        {:unknown, nil, subtotal} when is_number(subtotal) -> {:partial, subtotal}
        _ -> :unknown
      end

    assert actual == expected, "cost: expected #{inspect(expected)}, got #{inspect(actual)}"
    :ok
  end

  @doc """
  Return the first matching event from a collected list, or fail the assertion.

  Accepts `ExAgent.Event` structs and elements of `ExAgent.run_stream/3`. The
  optional predicate receives the payload. For `:child` it receives a pair of
  the child lineage and its stream element. Collect the stream once before
  asserting on it.
  """
  @spec assert_event([event()], atom(), (term() -> as_boolean(term()))) :: event()
  def assert_event(events, type, predicate \\ fn _ -> true end) do
    label = "ExAgent.Case.assert_event"

    Options.check!(
      is_list(events) and not List.improper?(events),
      label,
      :events,
      "a collected list"
    )

    Options.check!(is_atom(type), label, :type, "an atom")
    Options.check!(is_function(predicate, 1), label, :predicate, "a function of arity 1")

    event =
      Enum.find(events, fn
        %Event{type: ^type, payload: payload} -> predicate.(payload)
        {^type, payload} -> predicate.(payload)
        {^type, lineage, value} when type == :child -> predicate.({lineage, value})
        _ -> false
      end)

    assert event != nil, "expected event #{inspect(type)} with a matching payload"
    event
  end

  defp count(:unknown, _), do: {:unknown, nil}
  defp count(coverage, tokens), do: {coverage, tokens}

  defp observation(%Result{} = result), do: {result, nil}

  defp observation(%RunError{partial: %Result{} = result, reason: reason}),
    do: {result, reason || :error}

  defp observation({tag, %Result{} = result}) when tag in [:ok, :result], do: observation(result)
  defp observation({:error, %RunError{} = error}), do: observation(error)
  defp observation(_), do: flunk("expected an agent result or a run error with a partial result")
end
