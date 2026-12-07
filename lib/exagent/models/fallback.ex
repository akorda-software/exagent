defmodule ExAgent.Models.Fallback do
  @moduledoc stability: :stable
  @moduledoc """
  Retries transient provider failures and falls back to other models.

  **Stability — Stable.**

      primary = ExAgent.Models.ReqLLM.new(model: ..., foreign_history: :portable)
      backup = ExAgent.Models.ReqLLM.new(model: ..., foreign_history: :portable)

      model = ExAgent.Models.Fallback.new(models: [primary, backup])
      ExAgent.new(model: model, tools: tools)

  Each model request tries `models` in order. A candidate whose optional
  no-IO continuation preflight reports a history from another target, routing
  or mode (`%ExAgent.RequestError{reason: {:continuation_mismatch, _}}`) is
  skipped without a request or retry. Other preflight errors end the request
  before dispatching that candidate, including a later candidate's preflight
  inside a nested fallback. Ordinary runs can use candidates without a
  preflight callback.
  When a run opens its execution scope, an invalid fallback group fails with
  `{:model_request_failed, %ExAgent.RequestError{provider: :fallback, reason:
  {:invalid_option, field}}}` before the first request is counted; `request/4`
  and `request_stream/4` return the same `RequestError`. Explicit continuation
  preflight returns `{:invalid_option, field}` as the error reason.
  Persisted continuations require the callback on every candidate, including
  models in nested fallbacks. Selection calls validators in order and stops at
  the first acceptance or terminal error. A model is retried up to
  `:max_retries` times with exponential backoff (`:backoff_ms` doubling up to
  `:max_backoff_ms`, with jitter) and then the next model is tried at once. Only
  failures that returned no output are retried or fall back:

    * `ExAgent.RequestError` with an HTTP status in `:retry_statuses` (default
      408, 429, 500, 502, 503, 504 and 529), with no partial response or
      a report carrying only usage. Reported counters are accumulated across
      dispatched attempts;
    * with `retry_transport: true`, also connection failures, a timeout
      waiting for the first stream event, and total timeouts. The provider may already
      have processed (and billed) such a request, so this is opt-in.

  A gateway may still bill an upstream attempt behind a 502 or 504. Other
  errors, including configuration errors detected before IO, return
  immediately. A streaming request is retried only when its first event is a
  retryable error. An incomplete model reply commits the attempt. The first
  nonterminal event commits the stream, even a
  `:usage` update that produced no public text. A later failure returns the
  error and its usage without making another provider attempt.
  A buffered result that violates `c:ExAgent.Model.request/4` ends the request
  with a `RequestError` whose reason is `:invalid_model_result` before
  the response or candidate state is used. Fallback's own failures use
  `provider: :fallback`.

  A retryable HTTP error can supply `RequestError.retry_after_ms`. The same
  candidate waits for at least this delay. Time spent in synchronous retry
  telemetry handlers counts toward the wait. If the hint exceeds
  `:max_backoff_ms`, or the retry delay with or without a hint cannot fit
  before the run deadline, Fallback skips the candidate's remaining retries
  and can send a request to the next configured model immediately.

  With `:fallback_on_quota_denial` enabled, a confirmed host rate limiter
  refusal skips the leaf's remaining retries and continues with compatible
  backups. Local admission checks for capacity without joining the FIFO
  queue. The default is `false`. The opt-in applies throughout that
  group's subtree. An unacknowledged permit ends the request. If every
  compatible leaf refuses before a dispatch, the run reports the shortest
  finite quota delay, then `:queue_full`, `:unknown`, or `:infinity` in that
  order. Each dispatched attempt uses its own permit.

  The loop counts one admitted model request however many attempts it makes.
  When a candidate supplies updated state in `RequestError.model`, Fallback
  retains it in the group and checks that state's optional continuation
  preflight before retrying the candidate. The retry event and backoff
  precede this check. Its own
  `RequestError.model` is the updated group when any attempt reported state.
  If an earlier dispatched attempt failed without a usage report, the
  answering candidate's usage is partial, including usage supplied in
  `RequestError.partial_response`. Strict metric limits can then stop the
  run before tools execute.
  Each ReqLLM candidate inherits its own receive timeout when `settings.timeout`
  is nil. The remaining run time caps the selected timeout. The run
  deadline (`ModelRequestParameters.deadline`) bounds all attempts together, so
  an expired deadline stops selection before the next candidate's preflight
  or dispatch. A preflight already running can finish. If selection exhausts
  the deadline, the caller receives the last dispatched error, or a total
  timeout when no attempt supplied one. A retry decision emits
  `[:exagent, :model, :retry]` telemetry before the wait and preflight.

  Different models only accept each other's responses in the history when
  configured for it, e.g. `ExAgent.Models.ReqLLM` with `foreign_history:
  :portable`; otherwise incompatible candidates are skipped and the request
  fails if none accepts the history. This lets a persisted history from a
  backup continue with that compatible model. If selection ends with only
  skipped candidates after a dispatched request failed, Fallback returns that
  provider error. If every candidate was skipped, it returns the first
  mismatch. Malformed history and other
  configuration errors remain terminal. The required capabilities must be present
  in every leaf before dispatch or continuation selection, including unused backups.
  `model_name/1` and `system/1` report the first model. A two-argument
  `estimate_cost` callback receives this fallback struct and the usage.
  To budget across candidates with different prices, pass the highest input
  rate and highest output rate across `models` to `ExAgent.CostGuard.estimator/1`.
  After the run, a response's `model_name` identifies a candidate only when
  the adapter supplies a name unique within the group.

  Build the group with `new/1`. Each leaf model must export `request/4`,
  `model_name/1` and `system/1`. Resolve catalogue entries and spec
  strings with `ExAgent.Model.resolve/2` first. The group checks its
  full candidate tree before dispatching. A provider error carrying an
  unusable replacement model struct ends the group with its prior usable state.
  """
  @behaviour ExAgent.Model

  alias ExAgent.{Model, ModelProfile, RequestError}
  alias ExAgent.Message.{Response, Usage}
  alias ExAgent.Run.RateAdmission
  alias ExAgent.Run.{StrictOutput, StrictTools}

  @retry_statuses [408, 429, 500, 502, 503, 504, 529]

  defstruct models: [],
            max_retries: 2,
            backoff_ms: 500,
            max_backoff_ms: 8_000,
            retry_statuses: @retry_statuses,
            retry_transport: false,
            fallback_on_quota_denial: false

  @type t :: %__MODULE__{
          models: [Model.model()],
          max_retries: non_neg_integer(),
          backoff_ms: non_neg_integer(),
          max_backoff_ms: non_neg_integer(),
          retry_statuses: [pos_integer()],
          retry_transport: boolean(),
          fallback_on_quota_denial: boolean()
        }

  @doc """
  Builds a fallback model from a keyword list; `:models` is required. Unknown,
  duplicate or missing options and invalid field values raise `ArgumentError`.
  To override defaults, pass `Keyword.merge(defaults, overrides)`.
  """
  @spec new(keyword()) :: t()
  def new(opts) do
    model = ExAgent.Options.struct!(__MODULE__, opts, "Models.Fallback", [:models])

    case validate_tree(model) do
      :ok ->
        model

      {:error, {:invalid_option, :models}} ->
        ExAgent.Options.invalid!(
          "Models.Fallback",
          :models,
          "a non-empty list of executable model structs " <>
            "(resolve catalogue entries with ExAgent.Model.resolve/2)"
        )

      {:error, {:invalid_option, key}} ->
        ExAgent.Options.invalid!("Models.Fallback", key, fallback_expectation(key))
    end
  end

  defp fallback_expectation(:max_retries), do: "an integer from 0 to 10"

  defp fallback_expectation(:backoff_ms),
    do: "non-negative integer :backoff_ms and :max_backoff_ms"

  defp fallback_expectation(:retry_statuses), do: "a list of HTTP statuses from 100 to 599"
  defp fallback_expectation(:retry_transport), do: "a boolean"
  defp fallback_expectation(:fallback_on_quota_denial), do: "a boolean"

  @type leaf_codec :: %{
          dump: (Model.model() -> {:ok, term()} | {:error, term()}),
          load: (Model.model(), term() -> {:ok, Model.model()} | {:error, term()})
        }

  @doc """
  Compose a continuation codec for this Fallback tree. Pass a leaf codec such
  as `ExAgent.Models.ReqLLM.codec/0` or a function that selects the codec from
  the supplied leaf model. Each selected codec must provide `dump/1` and
  `load/2` before its state can be stored. The codec stores each leaf's portable
  state in candidate order. Restore uses the matching host-configured tree
  for credentials, policies and other static options.
  """
  @spec codec(leaf_codec() | (Model.model() -> leaf_codec())) :: leaf_codec()
  def codec(%{dump: dump, load: load} = codec) when is_function(dump, 1) and is_function(load, 2),
    do: codec(fn _ -> codec end)

  def codec(resolve) when is_function(resolve, 1) do
    %{
      dump: fn %__MODULE__{} = model -> dump_state(model, resolve) end,
      load: fn %__MODULE__{} = model, data -> load_state(model, data, resolve) end
    }
  end

  def codec(_),
    do: raise(ArgumentError, "Fallback.codec expects a leaf codec or a codec selector")

  defp dump_state(%__MODULE__{models: models}, resolve) do
    with {:ok, data} <- map_state(models, &dump_state(&1, resolve)),
         do: {:ok, %{"version" => 1, "models" => data}}
  end

  defp dump_state(%module{} = model, resolve) do
    with %{dump: dump, load: load} when is_function(dump, 1) and is_function(load, 2) <-
           resolve.(model),
         {:ok, value} <- dump.(model),
         {:ok, portable} <- ExAgent.Tool.JSON.normalize(value) do
      {:ok, portable}
    else
      _ -> {:error, {:model_state_not_persistable, module}}
    end
  catch
    _, _ -> {:error, {:model_state_not_persistable, module}}
  end

  defp load_state(
         %__MODULE__{models: models} = model,
         %{"version" => 1, "models" => data} = saved,
         resolve
       )
       when map_size(saved) == 2 and is_list(data) do
    with false <- List.improper?(data),
         true <- length(data) == length(models),
         {:ok, restored} <-
           map_state(Enum.zip(models, data), fn {m, d} -> load_state(m, d, resolve) end) do
      {:ok, %{model | models: restored}}
    else
      _ -> {:error, :model_state_not_restorable}
    end
  end

  defp load_state(%__MODULE__{}, _, _), do: {:error, :model_state_not_restorable}

  defp load_state(%module{} = model, data, resolve) do
    with %{load: load} when is_function(load, 2) <- resolve.(model),
         {:ok, %^module{} = restored} <- load.(model, data),
         {:ok, binding} <- Model.continuation_binding(model),
         {:ok, ^binding} <- Model.continuation_binding(restored) do
      {:ok, restored}
    else
      _ -> {:error, :model_state_not_restorable}
    end
  catch
    _, _ -> {:error, :model_state_not_restorable}
  end

  defp map_state(models, transform) do
    Enum.reduce_while(models, {:ok, []}, fn model, {:ok, acc} ->
      case transform.(model) do
        {:ok, state} -> {:cont, {:ok, [state | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      error -> error
    end
  end

  @impl true
  def request(model, messages, settings, params) do
    case validate_request(model, messages, params) do
      :ok -> public_result(run_group(model, messages, settings, params))
      {:error, reason} -> {:error, own_error(reason)}
    end
  end

  @doc false
  def own_error(reason), do: RequestError.wrap(reason, :fallback)

  defp run_group(model, messages, settings, params) do
    attempt(model, messages, settings, params, fn child, settings, params ->
      result =
        case child do
          %__MODULE__{} -> run_group(child, messages, settings, params)
          _ -> Model.request(child, messages, settings, params)
        end

      case result do
        {:ok, %Response{} = response, %_{} = updated} ->
          if validate_candidate(updated) == :ok,
            do: {:ok, updated, response},
            else: {:error, own_error(:invalid_model_result)}

        {:error, _} = error ->
          error

        {tag, _} = error
        when is_struct(child, __MODULE__) and tag in [:terminal_error, :quota_denied] ->
          error

        :expired when is_struct(child, __MODULE__) ->
          :expired

        _ ->
          {:error, own_error(:invalid_model_result)}
      end
    end)
    |> case do
      {:ok, index, child, response, {current, _}, previous} ->
        {:ok, response_coverage(response, previous), put_model(current, index, child)}

      error ->
        error
    end
  end

  @impl true
  def request_stream(model, messages, settings, params) do
    case validate_request(model, messages, params) do
      :ok -> group_stream(model, messages, settings, params, :public)
      {:error, reason} -> {:error, own_error(reason)}
    end
  end

  @impl true
  def model_name(%{models: [first | _]}), do: Model.model_name(first)

  @impl true
  def system(%{models: [first | _]}), do: Model.system(first)

  @impl true
  def profile(%{models: models}) do
    profiles = Enum.map(models, &Model.profile/1)
    all? = fn key -> Enum.all?(profiles, &(Map.get(&1, key) == true)) end
    qualities = Enum.map(profiles, & &1.accounting_quality)

    %ModelProfile{
      supports_tools: all?.(:supports_tools),
      forced_tool_choice: profiles != [] and all?.(:forced_tool_choice),
      supports_image_input: all?.(:supports_image_input),
      supports_audio_input: all?.(:supports_audio_input),
      file_references: common_file_references(profiles),
      supports_image_tool_results: all?.(:supports_image_tool_results),
      supports_json_schema_output: all?.(:supports_json_schema_output),
      strict_output_modes: common_strict_output_modes(profiles),
      strict_tools: profiles != [] and all?.(:strict_tools),
      reasoning_binding:
        if(Enum.any?(profiles, &match?(%{reasoning_binding: :prefix}, &1)),
          do: :prefix,
          else: :none
        ),
      accounting_quality: accounting_quality(qualities)
    }
  end

  defp common_strict_output_modes([first | rest]) do
    Enum.reduce(rest, ModelProfile.strict_output_modes(first), fn profile, common ->
      supported = ModelProfile.strict_output_modes(profile)
      Enum.filter(common, &(&1 in supported))
    end)
  end

  defp common_strict_output_modes([]), do: []

  defp common_file_references([]), do: []

  defp common_file_references([first | rest]) do
    Enum.reduce(rest, ModelProfile.file_references(first), fn profile, common ->
      supported = ModelProfile.file_references(profile)
      Enum.filter(common, &(&1 in supported))
    end)
  end

  @impl true
  def validate_resume(%__MODULE__{} = model, messages, settings, params) do
    with :ok <- validate_request(model, messages, params) do
      if preflight_tree?(model),
        do: project_error(select(model, messages, settings, params, nil), {model, false}),
        else: {:error, :model_continuation_preflight_required}
    end
  end

  @doc false
  def validate_request(model, messages, params) do
    with :ok <- validate_tree(model), do: check_capabilities(model, messages, params)
  end

  defp check_capabilities(model, messages, params) do
    with :ok <- Model.validate_file_references(model, messages),
         :ok <- ModelProfile.check_request(profile(model), messages, params),
         :ok <- StrictOutput.check_request(model, params),
         :ok <- StrictTools.check_request(model, params) do
      :ok
    else
      {:error, reason} -> {:error, own_error(reason)}
    end
  end

  defp preflight_tree?(%__MODULE__{models: [_ | _] = models}),
    do: Enum.all?(models, &preflight_tree?/1)

  defp preflight_tree?(%__MODULE__{}), do: false
  defp preflight_tree?(%_{} = child), do: Model.resume_preflight?(child)
  defp preflight_tree?(_), do: false

  @impl true
  def continuation_binding(%{models: models}) do
    Enum.reduce_while(models, {:ok, []}, fn child, {:ok, acc} ->
      case Model.continuation_binding(child) do
        {:ok, binding} -> {:cont, {:ok, [binding | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, bindings} ->
        {:ok,
         %{"adapter" => "exagent.fallback", "version" => 2, "models" => Enum.reverse(bindings)}}

      error ->
        error
    end
  end

  # --- attempts --------------------------------------------------------------

  defp select(model, messages, settings, params, deadline) do
    case select_candidate(model, messages, settings, params, deadline, nil) do
      {:ok, _, _} -> :ok
      result -> result
    end
  end

  @doc false
  def authorize_first(model, messages, settings, params, gate) do
    case select_candidate(model, messages, settings, params, gate.scope.deadline, gate) do
      {:ok, path, %{permit: permit}} -> {:ok, %{gate | path: path, permit: permit}}
      {tag, reason} when tag in [:rate_error, :quota_denied] -> {:error, reason}
      {:error, reason} -> {:selection_error, RequestError.wrap(reason)}
      :expired -> {:error, :deadline_exceeded}
    end
  end

  # Use the same preflight walk for continuation validation and the first
  # authorization. Only the latter carries a quota gate.
  defp select_candidate(model, messages, settings, params, deadline, gate) do
    gate = inherit_quota_policy(gate, model)

    model.models
    |> Enum.with_index()
    |> Enum.reduce_while(nil, fn {child, index}, skipped ->
      result =
        if is_struct(child, __MODULE__) do
          select_candidate(child, messages, settings, params, deadline, gate)
        else
          with :ok <- candidate_preflight(child, messages, settings, params, deadline),
               {:ok, granted} <- permit_candidate(child, gate) do
            {:ok, [], granted}
          end
        end

      case skip_mismatch(result) do
        {:ok, path, granted} ->
          {:halt, {:ok, [index | path], granted}}

        {:quota_denied, _} = denial when gate.fallback? ->
          {:cont, sooner_refusal(skipped, denial)}

        {:quota_denied, reason} ->
          {:halt, {:rate_error, reason}}

        {:skip, error} ->
          {:cont, skipped || error}

        result ->
          {:halt, result}
      end
    end)
  end

  defp inherit_quota_policy(nil, _), do: nil

  defp inherit_quota_policy(gate, model),
    do: %{gate | fallback?: gate.fallback? or quota_fallback?(model)}

  defp quota_fallback?(model), do: Map.get(model, :fallback_on_quota_denial, false)

  defp permit_candidate(%__MODULE__{}, gate), do: {:ok, gate}
  defp permit_candidate(_, nil), do: {:ok, nil}
  defp permit_candidate(_, %{path: []} = gate), do: {:ok, gate}

  defp permit_candidate(child, gate) do
    case RateAdmission.authorize(gate, child) do
      {:ok, permit} ->
        {:ok, %{gate | path: [], permit: permit}}

      {:error, {:rate_limited, _, _} = reason} when gate.fallback? ->
        {:quota_denied, reason}

      {:error, reason} ->
        {:rate_error, reason}
    end
  end

  defp sooner_refusal(
         {:quota_denied, {:rate_limited, _, previous}} = skipped,
         {:quota_denied, {:rate_limited, _, wait}} = denial
       ) do
    if wait_order(wait) < wait_order(previous), do: denial, else: skipped
  end

  defp sooner_refusal(_, denial), do: denial

  defp wait_order(wait) when is_integer(wait), do: {0, wait}
  defp wait_order(:queue_full), do: {1, 0}
  defp wait_order(:unknown), do: {2, 0}
  defp wait_order(:infinity), do: {3, 0}

  defp candidate_preflight(child, messages, settings, params, deadline) do
    result =
      cond do
        not fits_deadline?(0, deadline) -> :expired
        is_struct(child, __MODULE__) -> select(child, messages, settings, params, deadline)
        Model.resume_preflight?(child) -> Model.validate_resume(child, messages, settings, params)
        true -> :ok
      end

    skip_mismatch(result)
  end

  defp skip_mismatch(
         {:error,
          %RequestError{
            reason: {:continuation_mismatch, kind},
            status: nil,
            transport: nil,
            partial_response: nil
          }} = error
       )
       when kind in [:target, :routing, :mode], do: {:skip, error}

  defp skip_mismatch(result), do: result

  defp attempt(model, messages, settings, params, fun) do
    params = %{params | rate_admission: inherit_quota_policy(params.rate_admission, model)}

    first =
      case params.rate_admission do
        %{path: [index | _]} -> index
        _ -> 0
      end

    plan =
      for {_, index} <- Enum.with_index(model.models),
          index >= first,
          retry <- 0..model.max_retries,
          do: {index, retry}

    attempt(plan, {model, false}, messages, settings, params, fun, nil, nil)
  end

  defp attempt([], current, _messages, _settings, params, _fun, skipped, last_error) do
    if fits_deadline?(0, params.deadline),
      do: project_error(last_error || skipped, current),
      else: expired_attempt(last_error, current)
  end

  defp attempt(
         [{index, retry} | rest],
         {model, _} = current,
         messages,
         settings,
         params,
         fun,
         skipped,
         last_error
       ) do
    child = Enum.at(model.models, index)

    {preflight, child_params} =
      case params.rate_admission do
        %{path: [^index | path]} = gate ->
          {:ok, %{params | rate_admission: %{gate | path: path}}}

        _ ->
          result =
            if retry == 0 or match?({:error, %RequestError{model: %_{}}}, last_error),
              do:
                candidate_preflight(
                  child,
                  messages,
                  settings,
                  %{params | rate_admission: nil},
                  params.deadline
                ),
              else: :ok

          {result, params}
      end

    case preflight do
      :expired ->
        expired_attempt(last_error, current)

      {:skip, error} ->
        # Discard the remaining attempts for this candidate. A retry may
        # already have been scheduled before its updated state was checked.
        rest = skip_retries(rest, index)
        attempt(rest, current, messages, settings, params, fun, skipped || error, last_error)

      :ok ->
        execute_attempt(
          index,
          retry,
          rest,
          current,
          messages,
          settings,
          child_params,
          fun,
          {skipped, last_error}
        )

      {:error, _} = error ->
        if fits_deadline?(0, params.deadline),
          do: terminal_error(undispatched_error(error, previous_usage(last_error)), current),
          else: expired_attempt(last_error, current)
    end
  end

  defp execute_attempt(
         index,
         retry,
         rest,
         {model, _} = current,
         messages,
         settings,
         params,
         fun,
         {skipped, last_error}
       ) do
    child = Enum.at(model.models, index)
    deadline = params.deadline

    case dispatch(child, settings, deadline, fn child, settings ->
           with {:ok, gate} <- permit_candidate(child, params.rate_admission) do
             fun.(child, settings, %{params | rate_admission: gate})
           end
         end) do
      :expired ->
        expired_attempt(last_error, current)

      {:ok, child, result} ->
        {:ok, index, child, result, current, previous_usage(last_error)}

      {:quota_denied, _} = denial when params.rate_admission.fallback? ->
        attempt(
          skip_retries(rest, index),
          current,
          messages,
          settings,
          later_attempt(params),
          fun,
          sooner_refusal(skipped, denial),
          last_error
        )

      {tag, reason} when tag in [:quota_denied, :rate_error] ->
        error = {:error, RateAdmission.request_error(reason)}
        terminal_error(undispatched_error(error, previous_usage(last_error)), current)

      {:terminal_error, reason} ->
        error = error_coverage({:error, reason}, previous_usage(last_error))
        {_, updated} = adopt_error(current, index, error)
        terminal_error(error, updated)

      {:error, reason} = error ->
        error = error_coverage(error, previous_usage(last_error))
        {update, current} = adopt_error(current, index, error)

        with :ok <- update,
             true <- retryable?(reason, model),
             {[{next, _} | _] = plan, delay} <-
               next_attempt(rest, index, retry, model, reason, deadline),
             true <- fits_deadline?(delay, deadline),
             :ok <- check_updated_capabilities(reason, current, messages, params) do
          wait_started = System.monotonic_time()

          ExAgent.Telemetry.execute(
            [:model, :retry],
            %{attempt: retry + 1, delay_ms: delay},
            %{model: Model.model_name(child), status: reason.status, fallback: next != index}
          )

          wait_for_retry(delay, wait_started)

          if fits_deadline?(0, deadline),
            do:
              attempt(plan, current, messages, settings, later_attempt(params), fun, nil, error),
            else: project_error(error, current)
        else
          {:error, %RequestError{}} = rejected ->
            terminal_error(undispatched_error(rejected, previous_usage(error)), current)

          :invalid_model ->
            terminal_error(error, current)

          _ ->
            project_error(error, current)
        end
    end
  end

  defp check_updated_capabilities(%RequestError{model: %_{}}, {group, _}, messages, params),
    do: check_capabilities(group, messages, params)

  defp check_updated_capabilities(_, _, _, _), do: :ok

  # A nested group with no dispatched error lets its parent retain an earlier one.
  defp later_attempt(%{rate_admission: nil} = params), do: params

  defp later_attempt(%{rate_admission: gate} = params),
    do: %{params | rate_admission: %{gate | path: nil, permit: nil}}

  defp expired_attempt(nil, _current), do: :expired
  defp expired_attempt(last_error, current), do: project_error(last_error, current)

  defp next_attempt([{index, _} | _] = rest, index, retry, model, error, deadline) do
    hint =
      case error do
        %RequestError{status: status, retry_after_ms: ms}
        when is_integer(status) and is_integer(ms) and ms >= 0 ->
          ms

        _ ->
          0
      end

    delay = max(backoff(model, retry), hint)

    if hint < ExAgent.Models.RetryAfter.overflow_ms() and delay <= model.max_backoff_ms and
         fits_deadline?(delay, deadline) do
      {rest, delay}
    else
      {skip_retries(rest, index), 0}
    end
  end

  defp next_attempt(rest, _, _, _, _, _), do: {rest, 0}

  defp skip_retries(rest, index), do: Enum.drop_while(rest, fn {next, _} -> next == index end)

  defp wait_for_retry(delay, started) do
    # Subtract whole elapsed milliseconds so the provider's minimum is preserved.
    elapsed = System.convert_time_unit(System.monotonic_time() - started, :native, :millisecond)
    remaining = delay - elapsed
    if remaining > 0, do: Process.sleep(remaining)
  end

  defp fits_deadline?(delay, deadline), do: is_nil(deadline) or now() + delay < deadline

  defp retryable?(%RequestError{reason: {:incomplete_response, _}}, _model), do: false

  defp retryable?(%RequestError{partial_response: nil, status: status}, model)
       when is_integer(status),
       do: status in model.retry_statuses

  defp retryable?(
         %RequestError{
           partial_response: %Response{
             parts: [],
             payload_omitted: nil,
             continuation: nil,
             finish_reason: nil,
             usage: %Usage{} = usage
           },
           status: status
         },
         model
       )
       when is_integer(status),
       do: status in model.retry_statuses and Usage.validate(usage) == :ok

  defp retryable?(%RequestError{partial_response: nil, status: nil} = error, model),
    do: model.retry_transport and (error.transport != nil or error.reason == {:timeout, :total})

  defp retryable?(_, _), do: false

  defp backoff(model, retry) do
    delay = min(model.backoff_ms * Integer.pow(2, retry), model.max_backoff_ms)
    if delay > 0, do: div(delay, 2) + :rand.uniform(div(delay, 2) + 1) - 1, else: 0
  end

  # Preflight can consume the remaining budget. Check at the dispatch boundary.
  defp dispatch(child, settings, nil, fun), do: fun.(child, settings)

  defp dispatch(child, settings, deadline, fun) do
    if deadline > now() do
      fun.(child, Model.attempt_settings(child, settings, deadline))
    else
      :expired
    end
  end

  defp put_model(model, index, child),
    do: %{model | models: List.replace_at(model.models, index, child)}

  defp adopt_error({model, _} = current, index, {:error, %RequestError{model: %_{} = child}}) do
    if validate_candidate(child) == :ok,
      do: {:ok, {put_model(model, index, child), true}},
      else: {:invalid_model, current}
  end

  defp adopt_error(current, _, _), do: {:ok, current}

  # RequestError.model describes the model the caller invoked, even if one child
  # supplied the updated state. A preflight result cannot supply that state.
  defp project_error({:error, %RequestError{} = reason}, {model, changed?}),
    do: {:error, %{reason | model: if(changed?, do: model)}}

  defp project_error(result, _), do: result

  defp terminal_error(error, current) do
    {:error, reason} = project_error(error, current)
    {:terminal_error, reason}
  end

  defp public_result({:terminal_error, reason}), do: {:error, reason}

  defp public_result({:quota_denied, reason}),
    do: {:error, RequestError.wrap(reason, :rate_limiter)}

  defp public_result(:expired),
    do: {:error, %RequestError{provider: :fallback, reason: {:timeout, :total}}}

  defp public_result(result), do: result

  defp previous_usage(nil), do: nil

  defp previous_usage(
         {:error, %RequestError{partial_response: %Response{usage: %Usage{} = usage}}}
       ),
       do: usage

  defp previous_usage(_), do: :unknown

  defp response_coverage(%Response{} = response, previous),
    do: %{response | usage: usage_coverage(response.usage, previous)}

  defp undispatched_error({:error, reason}, %Usage{} = previous) do
    reason = RequestError.wrap(reason)
    {:error, %{reason | partial_response: %Response{parts: [], usage: previous}}}
  end

  defp undispatched_error(error, _), do: error

  defp error_coverage(
         {:error, %RequestError{provider: provider, partial_response: nil}} = error,
         previous
       )
       when provider in [:rate_limiter, :spend_budget],
       do: undispatched_error(error, previous)

  defp error_coverage(
         {:error, %RequestError{partial_response: %Response{} = response} = reason},
         previous
       ),
       do: {:error, %{reason | partial_response: response_coverage(response, previous)}}

  defp error_coverage(
         {:error, %RequestError{partial_response: nil} = reason},
         %Usage{} = previous
       ),
       do:
         {:error,
          %{reason | partial_response: %Response{parts: [], usage: Usage.partial(previous)}}}

  defp error_coverage(error, _), do: error

  defp usage_coverage(%Usage{} = usage, :unknown) do
    if Usage.validate(usage) == :ok, do: Usage.partial(usage), else: usage
  end

  defp usage_coverage(nil, %Usage{} = previous), do: Usage.partial(previous)

  defp usage_coverage(%Usage{} = usage, %Usage{} = previous) do
    if Usage.validate(usage) == :ok, do: Usage.add(previous, usage), else: usage
  end

  defp usage_coverage(usage, _), do: usage

  # Strict accounting rejects qualified reports, so one such model taints the chain.
  defp accounting_quality(qualities) do
    cond do
      :normalized in qualities -> :normalized
      :estimated in qualities -> :estimated
      Enum.all?(qualities, &(&1 == :exact)) -> :exact
      true -> :unknown
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  # --- streaming -------------------------------------------------------------

  defp group_stream(model, messages, settings, params, visibility) do
    Stream.resource(
      fn ->
        case open_stream(model, messages, settings, params) do
          {:failed, error} when visibility == :public -> {:failed, public_result(error)}
          state -> state
        end
      end,
      &next_stream/1,
      &close_stream/1
    )
  end

  defp stream_child(%__MODULE__{} = child, messages, settings, params),
    do: group_stream(child, messages, settings, params, :nested)

  defp stream_child(child, messages, settings, params),
    do: Model.request_stream(child, messages, settings, params)

  defp open_stream(model, messages, settings, params) do
    attempt(model, messages, settings, params, fn child, settings, params ->
      stream = stream_child(child, messages, settings, params)

      case Enumerable.reduce(stream, {:cont, nil}, fn event, _ -> {:suspend, event} end) do
        {:suspended, :expired, continuation} when is_struct(child, __MODULE__) ->
          halt(continuation)
          :expired

        {:suspended, {tag, _} = error, continuation}
        when tag in [:error, :terminal_error, :quota_denied] ->
          halt(continuation)
          error

        {:suspended, event, continuation} ->
          {:ok, child, {event, continuation}}

        _ ->
          {:error, own_error(:incomplete_stream)}
      end
    end)
    |> case do
      {:ok, index, _child, {event, continuation}, current, previous} ->
        {:first, index, event, continuation, current, previous}

      error ->
        {:failed, error}
    end
  end

  defp next_stream({:first, index, event, continuation, current, previous}),
    do: {[wrap(event, current, index, previous)], {:open, index, continuation, current, previous}}

  defp next_stream({:open, index, continuation, current, previous}) do
    case continuation.({:cont, nil}) do
      {:suspended, event, continuation} ->
        {[wrap(event, current, index, previous)], {:open, index, continuation, current, previous}}

      _ ->
        {:halt, :done}
    end
  end

  defp next_stream({:failed, error}), do: {[error], :done}
  defp next_stream(:done), do: {:halt, :done}

  defp wrap({:response, response, child}, {model, _}, index, previous) do
    if validate_candidate(child) == :ok,
      do: {:response, response_coverage(response, previous), put_model(model, index, child)},
      else: {:error, own_error(:invalid_stream_event)}
  end

  defp wrap({:error, _} = error, current, index, previous) do
    {_, updated} = adopt_error(current, index, error)
    project_error(error_coverage(error, previous), updated)
  end

  defp wrap({:usage, usage}, _current, _index, previous),
    do: {:usage, usage_coverage(usage, previous)}

  defp wrap(event, _current, _index, _previous), do: event

  defp close_stream({:first, _, _, continuation, _, _}), do: halt(continuation)
  defp close_stream({:open, _, continuation, _, _}), do: halt(continuation)
  defp close_stream(_), do: :ok

  defp halt(continuation) do
    continuation.({:halt, nil})
    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  # --- validation ------------------------------------------------------------

  @doc false
  def validate_tree(%__MODULE__{} = model) do
    cond do
      not (is_list(model.models) and model.models != [] and not List.improper?(model.models)) ->
        {:error, {:invalid_option, :models}}

      not (is_integer(model.max_retries) and model.max_retries in 0..10) ->
        {:error, {:invalid_option, :max_retries}}

      not (is_integer(model.backoff_ms) and model.backoff_ms >= 0 and
             is_integer(model.max_backoff_ms) and model.max_backoff_ms >= 0) ->
        {:error, {:invalid_option, :backoff_ms}}

      not (is_list(model.retry_statuses) and not List.improper?(model.retry_statuses) and
               Enum.all?(model.retry_statuses, &(&1 in 100..599))) ->
        {:error, {:invalid_option, :retry_statuses}}

      not is_boolean(model.retry_transport) ->
        {:error, {:invalid_option, :retry_transport}}

      not is_boolean(quota_fallback?(model)) ->
        {:error, {:invalid_option, :fallback_on_quota_denial}}

      true ->
        Enum.reduce_while(model.models, :ok, fn child, :ok ->
          case validate_candidate(child) do
            :ok -> {:cont, :ok}
            error -> {:halt, error}
          end
        end)
    end
  end

  defp validate_candidate(%__MODULE__{} = nested), do: validate_tree(nested)

  defp validate_candidate(%module{}) do
    if Code.ensure_loaded?(module) and function_exported?(module, :request, 4) and
         function_exported?(module, :model_name, 1) and function_exported?(module, :system, 1),
       do: :ok,
       else: {:error, {:invalid_option, :models}}
  end

  defp validate_candidate(_), do: {:error, {:invalid_option, :models}}
end
