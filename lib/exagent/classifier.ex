defmodule ExAgent.Classifier do
  @moduledoc stability: :candidate
  @moduledoc """
  A bounded choice among host-defined labels. Use a stock Decisions model,
  a host-owned Nx serving, or a custom adapter.

  **Stability — Candidate.**

      adapter = ExAgent.Classifier.ReqLLM.new("openai:gpt-6-luna")

      classifier = ExAgent.Classifier.new(
        adapter: adapter,
        instructions: "Which department should handle this request?",
        labels: %{"billing" => "Payments and refunds", "support" => "Other requests"}
      )

  A call returns the label, optional confidence, and qualified usage. An error
  after dispatch retains any available usage. Unknown measurements stay
  unknown. The adapter receives UTF-8 text or normalized JSON objects and
  arrays, and supplies a bounded result. Only the host configures the policy,
  provider, credentials and limits.
  """

  alias ExAgent.{CallTimeout, Eval, ExecutionScope, Guardrail, Options, RateLimiter, Retention}
  alias ExAgent.{Run, RunStream, RuntimeTask, Tool}
  alias ExAgent.Classifier.{Error, Guard, Identity, Result}
  alias ExAgent.Message.Usage
  alias ExAgent.Tool.JSON
  alias ExAgent.UsageLimits.Budget

  @defaults [
    instructions: "Choose the category that fits the input.",
    timeout: 30_000,
    max_input_bytes: 65_536,
    rate_limiter: nil,
    estimated_tokens: nil
  ]
  @label "Classifier"
  @type input :: String.t() | map() | list()
  @type request :: %{
          labels: %{String.t() => String.t()},
          instructions: String.t(),
          timeout: pos_integer()
        }
  @type outcome :: {:ok, Result.t()} | {:error, Error.t()}
  @opaque guardrail :: Guard.t()
  @type guard_stage :: Guardrail.stage()

  @derive {Inspect, only: [:identity]}
  @enforce_keys [:adapter, :identity, :labels, :instructions, :timeout, :max_input_bytes]
  defstruct @enforce_keys ++ [:rate_limiter, :estimated_tokens]
  @opaque t :: %__MODULE__{}

  @doc false
  @spec limit_timeout(t(), non_neg_integer() | :infinity) :: t()
  def limit_timeout(%__MODULE__{} = classifier, limit),
    do: %{classifier | timeout: min(classifier.timeout, limit)}

  @doc "Return a stable provider and model name for admission and accounting."
  @callback identity(struct()) :: {String.t(), String.t()}

  @doc "Classify the admitted input. The runtime bounds the call to the supplied timeout."
  @callback classify(adapter :: struct(), input(), request()) :: outcome()

  @doc "Declare the quality that token-limit preflight should expect from this adapter."
  @callback accounting_quality(struct()) :: ExAgent.ModelProfile.accounting_quality()
  @optional_callbacks accounting_quality: 1

  @doc """
  Build a classifier with an adapter struct and 2–32 string labels. Label
  identifiers use 1–64 ASCII letters, digits, dots, underscores or hyphens.
  Descriptions are UTF-8 strings of up to 1,024 bytes. Instructions are UTF-8
  and at most 4,096 bytes.

  The options `:max_input_bytes` and `:timeout` default to 65,536 bytes
  and 30,000 ms. Set `:rate_limiter` to use the configured admission quota.
  A matching TPM bucket needs an explicit positive `:estimated_tokens` for
  the entire request. A reservation supplies quota evidence only.
  """
  @spec new(keyword()) :: t()
  def new(opts) do
    opts = Options.validate!(opts, @label, [:adapter, :labels] ++ @defaults, [:adapter, :labels])

    Options.check!(labels?(opts[:labels]), @label, :labels, "2 to 32 labels with descriptions")

    Options.check!(
      text?(opts[:instructions], 4096),
      @label,
      :instructions,
      "1 to 4096 bytes of UTF-8"
    )

    Options.check!(
      positive?(opts[:max_input_bytes]),
      @label,
      :max_input_bytes,
      "a positive integer"
    )

    Options.check!(positive?(opts[:timeout]), @label, :timeout, "a positive timeout")
    CallTimeout.validate!(opts[:timeout])

    limiter = opts[:rate_limiter]
    estimate = opts[:estimated_tokens]

    Options.check!(
      is_nil(limiter) or RateLimiter.server?(limiter),
      @label,
      :rate_limiter,
      "a limiter"
    )

    Options.check!(
      is_nil(estimate) or positive?(estimate),
      @label,
      :estimated_tokens,
      "a positive integer"
    )

    struct!(__MODULE__, Keyword.put(opts, :identity, identity!(opts[:adapter])))
  end

  @doc "Classify one input with the classifier's deadline and rate limiter."
  @spec classify(t(), input()) :: outcome()
  def classify(%__MODULE__{} = classifier, input),
    do: classify_until(classifier, input, :infinity)

  @doc false
  def classify_until(%__MODULE__{} = classifier, input, deadline),
    do: execute(classifier, input, nil, :direct, nil, deadline)

  @doc """
  Build a blocking input, stream, output, tool-input or tool-output guard. Set
  `:allow` to a nonempty list of declared labels. Any other label trips the
  guard. Backend errors fail the check. The guard contributes an admitted
  request and qualified usage to the run tree.

  A `:stream` guard takes the window options of `ExAgent.Guardrail.stream/3`.
  Each reviewed window can admit its own request. Supply a one-argument
  `:input` projector for `:stream`, `:tool_input` and `:tool_output`.
  These stages receive a window, a tool call and a tool return respectively.
  Choose the text or JSON data suitable for the classifier. The projector
  defaults to the identity function at the `:input` and `:output` stages.

  Use this guard in non-durable runs with an execution scope. C7 rejects it
  at admission. Use `tool/2` for a classifier call inside a durable run.
  Output guards gate delivery and use the ordinary guardrail preview policy.
  """
  @spec guardrail(t(), guard_stage(), String.t(), keyword()) :: guardrail()
  def guardrail(%__MODULE__{} = classifier, stage, name, opts) do
    label = "Classifier.guardrail"

    Options.check!(
      stage in [:input, :stream, :output, :tool_input, :tool_output],
      label,
      :stage,
      ":input, :stream, :output, :tool_input or :tool_output"
    )

    window_keys = if stage == :stream, do: [:max_bytes, :max_ms], else: []
    allowed = window_keys ++ [:allow, input: &Function.identity/1]

    required =
      if stage in [:stream, :tool_input, :tool_output], do: [:allow, :input], else: [:allow]

    opts = Options.validate!(opts, label, allowed, required)

    window =
      if stage == :stream, do: Guardrail.stream_window!(Keyword.take(opts, window_keys), label)

    Options.check!(Guardrail.identifier?(name), label, :name, "a guard identifier")
    Options.check!(is_function(opts[:input], 1), label, :input, "a one-argument projector")
    allow = declared_labels!(classifier, opts[:allow], label, :allow)

    %Guard{
      classifier: classifier,
      stage: stage,
      name: name,
      allow: allow,
      input: opts[:input],
      window: window
    }
  end

  @doc """
  Build an `ExAgent.Eval` evaluator. Set `:input` to a function that projects
  an Eval outcome and `:pass` to a nonempty list of passing labels. Set
  `:version` when comparing reports or observing live runs. Errors fail
  grading and any available usage enters the grading report.

  Classifier evaluators refuse ExAgent cassette runs because the cassette
  format holds chat requests. They use the same classifier for offline
  adapters, loopback fixtures or live calls made without an ExAgent cassette.
  """
  @spec evaluator(t(), String.t(), keyword()) :: ExAgent.Eval.Evaluator.t()
  def evaluator(%__MODULE__{} = classifier, name, opts) do
    label = "Classifier.evaluator"
    opts = Options.validate!(opts, label, [:pass, :input, :version], [:pass, :input])
    Options.check!(text?(name, 512), label, :name, "1 to 512 bytes of UTF-8")
    Options.check!(is_function(opts[:input], 1), label, :input, "a one-argument projector")
    pass = declared_labels!(classifier, opts[:pass], label, :pass)
    input = opts[:input]

    score = fn outcome ->
      if outcome[:fixture] do
        fixture_error()
      else
        with {:ok, input} <- Guard.project(input, outcome),
             {:ok, %Result{usage: usage} = result} <- classify(classifier, input) do
          {result |> ExAgent.Verdict.classified(pass) |> ExAgent.Verdict.score(), nil, usage}
        else
          {:error, %Error{reason: reason, usage: usage}} ->
            grade_error(reason, usage)

          {:error, :invalid_input} ->
            grade_error(:invalid_input, nil)
        end
      end
    end

    Eval.evaluator(name, score, model: classifier.identity, version: opts[:version])
  end

  @doc """
  Build a pure Flow selector from a map of labels to declared step IDs.
  By default it reads `"label"` from the Flow input. The host runs the
  classifier before starting the Flow and commits the confirmed label as
  input. The selected step is recorded by the ordinary Flow checkpoint.
  """
  @spec selector(%{String.t() => String.t()}, (term() -> term())) ::
          (term() -> {:ok, String.t()} | {:error, :no_classifier_route})
  def selector(routes, label_from_input \\ &input_label/1) do
    valid? =
      is_map(routes) and not is_struct(routes) and map_size(routes) in 1..32 and
        Enum.all?(routes, fn {label, id} -> Guardrail.identifier?(label) and text?(id, 512) end)

    Options.check!(valid?, "Classifier.selector", :routes, "a map of labels to step IDs")

    Options.check!(
      is_function(label_from_input, 1),
      "Classifier.selector",
      :input,
      "a one-argument projector"
    )

    fn input ->
      case Map.fetch(routes, label_from_input.(input)) do
        {:ok, id} -> {:ok, id}
        :error -> {:error, :no_classifier_route}
      end
    end
  end

  @doc """
  Build a tool that accepts a `"text"` argument and returns the selected
  `"label"` and optional `"confidence"`. Set `:name` to override
  `"classify"` and `:requires_approval` to require the usual tool approval.

  The write effect covers remote inference and its potential charge. C7
  journals the decision and qualified usage as a tool outcome. An ambiguous
  result requires reconciliation. Live runs account for the classifier as a
  request in the shared execution scope, as they do for classifier guards.
  The tool never requests a model retry.
  """
  @spec tool(t(), keyword()) :: Tool.t()
  def tool(%__MODULE__{} = classifier, opts \\ []) do
    opts = Options.validate!(opts, "Classifier.tool", name: "classify", requires_approval: false)

    Tool.new(
      name: opts[:name],
      description: "Classify text using the host's classification policy.",
      requires_approval: opts[:requires_approval],
      effect: :write,
      max_retries: 0,
      parameters_json_schema: %{
        "type" => "object",
        "properties" => %{
          "text" => %{
            "type" => "string",
            "minLength" => 1,
            "maxLength" => classifier.max_input_bytes
          }
        },
        "required" => ["text"],
        "additionalProperties" => false
      },
      call:
        JSON.with_string_keys(fn ctx, %{"text" => text} ->
          tool_outcome(
            execute(classifier, text, ctx.execution_scope, tool_mode(ctx), ctx.agent_name)
          )
        end)
    )
  end

  @doc false
  def classify_guard(classifier, input, %ExecutionScope{fixture: nil} = scope) do
    if ExecutionScope.durable?(scope),
      do: error(:classifier_continuation),
      else: execute(classifier, input, scope, :guard)
  end

  def classify_guard(_, _, %ExecutionScope{}), do: error(:cassette_unsupported)
  def classify_guard(_, _, _), do: error(:execution_scope_required)

  defp execute(classifier, input, scope, mode, agent \\ nil, deadline \\ :infinity) do
    deadline = min(deadline, (scope && scope.deadline) || :infinity)
    deadline = min(deadline, CallTimeout.deadline(classifier.timeout))

    with {:ok, input} <- normalize_input(input, classifier.max_input_bytes),
         :ok <- ready(scope, deadline),
         {:ok, quota} <- reserve(classifier, scope, deadline) do
      try do
        deadline = RateLimiter.attempt_deadline(quota, deadline)
        id = Run.new_id("classification")

        with :ok <- RateLimiter.dispatch(quota),
             :ok <- ready(scope, deadline),
             {:ok, spend} <- reserve_budget(classifier, scope, id, deadline, agent) do
          try do
            case admit(classifier, scope, mode, id) do
              {:ok, request_id} ->
                dispatch(classifier, input, scope, request_id, deadline, quota, spend)

              {:error, reason} ->
                admission_error(reason)
            end
          after
            Budget.release(spend)
          end
        else
          {:error, reason} -> admission_error(reason)
        end
      after
        RateLimiter.release(quota)
      end
    else
      {:error, reason} -> admission_error(reason)
    end
  end

  defp reserve_budget(classifier, scope, id, deadline, agent) do
    labels = %{"agent" => agent, "model" => classifier.identity.name, "kind" => "classification"}
    Budget.reserve(scope_budget(scope), id, deadline, nil, labels)
  end

  defp ready(scope, deadline) do
    with :ok <- RunStream.check_cancellation(),
         :ok <- ExecutionScope.check_lease(scope) do
      if CallTimeout.remaining(deadline) > 0, do: :ok, else: {:error, :deadline_exceeded}
    end
  end

  defp reserve(classifier, scope, deadline) do
    limiter = scope_limiter(scope) || classifier.rate_limiter
    %Identity{provider: provider, name: name} = classifier.identity

    if limiter,
      do:
        RateLimiter.reserve(limiter, {provider, name}, classifier.estimated_tokens, 0, deadline),
      else: {:ok, nil}
  end

  defp scope_limiter(%ExAgent.ExecutionScope{admission: {limiter, _budget}}), do: limiter
  defp scope_limiter(_), do: nil
  defp scope_budget(%ExAgent.ExecutionScope{admission: {_, budget}}), do: budget
  defp scope_budget(_), do: nil

  defp tool_mode(%{execution_scope: %ExecutionScope{} = scope, call_ref: ref})
       when is_binary(ref) do
    if ExecutionScope.durable?(scope), do: :tool, else: {:live_tool, ref}
  end

  defp tool_mode(_), do: :tool

  defp admit(classifier, scope, {:live_tool, ref}, _id),
    do: admit(classifier, scope, :guard, ExecutionScope.tool_request_id(ref))

  defp admit(classifier, scope, :guard, id) do
    with :ok <- ExecutionScope.admit_request(scope, id, classifier.identity), do: {:ok, id}
  end

  defp admit(_, _, _, _), do: {:ok, nil}

  defp dispatch(classifier, input, scope, id, deadline, permit, spend) do
    try do
      with :ok <- ready(scope, deadline),
           :ok <- check_reserved(scope, id),
           :ok <- RateLimiter.started(permit),
           :ok <- Budget.started(spend) do
        outcome = invoke(classifier, input, deadline)
        usage = elem(outcome, 1).usage
        quota = RateLimiter.finish(permit, {token_total(usage), nil}, usage)
        Budget.finish(spend, usage, match?({:ok, _}, outcome), nil)

        case record_usage(scope, id, usage) do
          :ok -> settled(outcome, quota, deadline)
          {:error, reason} -> error(reason, usage)
        end
      else
        {:error, reason} -> admission_error(reason)
      end
    after
      if id, do: ExecutionScope.finish_request(scope, id)
    end
  end

  defp check_reserved(_, nil), do: :ok
  defp check_reserved(scope, id), do: ExecutionScope.check_reserved_request(scope, id)
  defp record_usage(_, nil, _usage), do: :ok
  defp record_usage(scope, id, usage), do: ExecutionScope.record_usage(scope, id, usage, true)

  defp token_total(%Usage{} = usage) do
    case Usage.available_measurements(usage) do
      %{input_tokens: input, output_tokens: output} -> input + output
      _ -> nil
    end
  end

  defp token_total(nil), do: nil

  # A completed task can already be in the caller's mailbox when it gets
  # scheduled again. Settle its usage, but never act on an expired decision.
  defp settled({:ok, result} = outcome, quota, deadline) do
    if quota == {:error, :deadline_exceeded} or CallTimeout.remaining(deadline) == 0,
      do: error(:deadline_exceeded, result.usage),
      else: outcome
  end

  defp settled(outcome, _, _), do: outcome

  defp invoke(classifier, input, deadline) do
    case RuntimeTask.run_until(deadline, fn -> call_adapter(classifier, input, deadline) end) do
      {:ok, outcome} -> outcome
      {:exit, _} -> unconfirmed()
      :timeout -> unconfirmed()
    end
  end

  defp call_adapter(classifier, input, deadline) do
    request = %{
      labels: classifier.labels,
      instructions: classifier.instructions,
      timeout: CallTimeout.remaining(deadline)
    }

    if request.timeout > 0 do
      %module{} = adapter = classifier.adapter
      normalize_outcome(module.classify(adapter, input, request), classifier.labels)
    else
      error(:deadline_exceeded)
    end
  rescue
    _ -> unconfirmed()
  catch
    _, _ -> unconfirmed()
  end

  defp normalize_outcome({:ok, %Result{usage: report} = result}, labels) do
    {usage, error} = normalize_usage(report)

    cond do
      error -> error(error, usage)
      not result_fields?(result) -> error(:invalid_response, usage)
      not Map.has_key?(labels, result.label) -> error(:invalid_response, usage)
      not confidence?(result.confidence) -> error(:invalid_response, usage)
      true -> {:ok, %{result | label: Retention.detach_slices(result.label), usage: usage}}
    end
  end

  defp normalize_outcome({:error, %Error{reason: reason, usage: report}}, _)
       when reason in [
              :refused,
              :invalid_response,
              :provider_rejected,
              :result_unconfirmed,
              :unsupported_model,
              :invalid_provider_options,
              :unavailable
            ] do
    if is_nil(report) and reason in [:unsupported_model, :invalid_provider_options, :unavailable] do
      error(reason)
    else
      {usage, usage_error} = normalize_usage(report)
      terminal_reason = if reason == :result_unconfirmed, do: reason, else: usage_error || reason
      error(terminal_reason, usage)
    end
  end

  defp normalize_outcome(_, _), do: error(:invalid_response, Usage.qualify(nil))

  defp result_fields?(result) do
    map_size(result) == map_size(%Result{label: nil, usage: nil}) and
      Map.has_key?(result, :label) and Map.has_key?(result, :confidence)
  end

  defp normalize_usage(nil), do: {Usage.qualify(nil), nil}

  defp normalize_usage(report) do
    if Usage.validate(report) == :ok,
      do: Retention.retain_usage(Usage.qualify(report)),
      else: {Usage.qualify(nil), :invalid_response}
  end

  defp confidence?(nil), do: true
  defp confidence?(n), do: is_number(n) and n >= 0 and n <= 1

  defp normalize_input(text, limit) when is_binary(text) do
    cond do
      byte_size(text) > limit -> {:error, :input_limit}
      not text?(text, limit) -> {:error, :invalid_input}
      true -> {:ok, text}
    end
  end

  defp normalize_input(value, limit) when is_map(value) or is_list(value) do
    with {:ok, normalized} <- JSON.normalize(value),
         {:ok, encoded} <- Jason.encode_to_iodata(normalized),
         true <- IO.iodata_length(encoded) <= limit do
      {:ok, normalized}
    else
      false -> {:error, :input_limit}
      _ -> {:error, :invalid_input}
    end
  end

  defp normalize_input(_, _), do: {:error, :invalid_input}

  defp identity!(%module{} = adapter) do
    with true <- Code.ensure_loaded?(module),
         true <-
           function_exported?(module, :classify, 3) and function_exported?(module, :identity, 1),
         {provider, name} <- module.identity(adapter),
         true <- text?(provider, 256) and text?(name, 256) do
      quality =
        if function_exported?(module, :accounting_quality, 1),
          do: module.accounting_quality(adapter),
          else: :unknown

      if quality in [:normalized, :estimated, :exact, :unknown],
        do: %Identity{provider: provider, name: name, quality: quality},
        else: invalid_adapter!()
    else
      _ -> invalid_adapter!()
    end
  rescue
    _ -> invalid_adapter!()
  catch
    _, _ -> invalid_adapter!()
  end

  defp identity!(_), do: invalid_adapter!()
  @spec invalid_adapter!() :: no_return()
  defp invalid_adapter!, do: Options.invalid!(@label, :adapter, "a classifier adapter struct")

  defp labels?(labels) do
    is_map(labels) and not is_struct(labels) and map_size(labels) in 2..32 and
      Enum.all?(labels, fn {label, description} ->
        Guardrail.identifier?(label) and text?(description, 1024)
      end)
  end

  defp declared_labels!(classifier, labels, caller, key) do
    valid? =
      is_list(labels) and labels != [] and not List.improper?(labels) and
        Enum.all?(labels, &Map.has_key?(classifier.labels, &1))

    Options.check!(valid?, caller, key, "a nonempty list of declared labels")
    Enum.uniq(labels)
  end

  defp input_label(%{"label" => label}), do: label
  defp input_label(_), do: nil
  defp positive?(n), do: is_integer(n) and n > 0
  defp text?(s, limit), do: is_binary(s) and byte_size(s) in 1..limit and String.valid?(s)

  defp tool_outcome({:ok, result}),
    do: {:ok, %{"label" => result.label, "confidence" => result.confidence}, result.usage}

  defp tool_outcome({:error, %Error{reason: :result_unconfirmed, usage: usage}}),
    do: {:unknown, :result_unconfirmed, Usage.partial(usage)}

  defp tool_outcome({:error, %Error{usage: nil}}),
    do: {:tool_error, "Classification could not be admitted."}

  defp tool_outcome({:error, %Error{usage: usage}}),
    do: {:tool_error, "Classification ended without a label.", usage}

  defp fixture_error do
    error = ExAgent.RequestError.wrap(:cassette_unsupported, :fixture)
    {:error, {:model_request_failed, error}}
  end

  defp grade_error(reason, usage) do
    label = if is_atom(reason), do: Atom.to_string(reason), else: "admission_failed"
    {:error, "classifier failed (" <> label <> ")", usage || Usage.qualify(nil)}
  end

  defp admission_error(:result_unconfirmed), do: error(:quota_admission_unconfirmed)
  defp admission_error(reason), do: error(reason)
  defp unconfirmed, do: error(:result_unconfirmed, Usage.qualify(nil))
  defp error(reason, usage \\ nil), do: {:error, %Error{reason: reason, usage: usage}}
end
