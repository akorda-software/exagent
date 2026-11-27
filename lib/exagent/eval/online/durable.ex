defmodule ExAgent.Eval.Online.Durable do
  @moduledoc stability: :candidate
  @moduledoc """
  Resolve online evaluators for a host's `ExAgent.Jobs.Durable` worker.

  **Stability — Candidate.**

  In the worker's `resolve/2`, match the evaluator name and exact version, then
  return `resolve/5` for that evaluator. Use a dedicated worker and queue.
  The only effect of this background job is evaluation, which uses the safe
  sample captured by the host. The target's run, tools and C7 record are only
  sources of confirmed evidence. Durable job admission retains evaluation
  input text only when the host opted in and explicitly supplied it.
  """

  alias ExAgent.{Eval, Options, Tool}
  alias ExAgent.Continuation.Record
  alias ExAgent.Eval.Online
  alias ExAgent.Eval.Online.{Sample, Scoring}
  alias ExAgent.Jobs.Durable, as: Jobs

  @compile {:no_warn_undefined, Jobs}
  @label "Eval.Online.Durable"
  @active ~w(queued starting running pending ready approved expiry_due)a
  @settled_failures ~w(failed cancelled denied expired)a

  @doc false
  def seed(scope, run_id, evaluator, version) do
    :crypto.hash(:sha256, :erlang.term_to_binary({scope, run_id, evaluator, version}))
  end

  @doc """
  Erase durable grades for an evaluated run in the evaluator's dedicated Jobs
  scope. Use the exact evaluator name and version passed to the collector.
  Stop admission for this run first. In-flight or unconfirmed result exports
  keep the receipt. The host manages copies already accepted by its exporter.
  """
  @spec erase_run({Jobs.t(), String.t(), String.t()}, String.t()) ::
          ExAgent.Retention.outcome() | {:error, term()}
  def erase_run(config, run_id) do
    :ok = validate_erasure!(config, run_id)
    {jobs, evaluator, version} = config
    <<nonce::binary-size(16), _::binary>> = seed(jobs.namespace, run_id, evaluator, version)
    Jobs.erase_evaluation(jobs, nonce)
  end

  @doc false
  def validate_erasure!({%{__struct__: Jobs, namespace: scope}, evaluator, version}, run_id) do
    Options.check!(
      Enum.all?([scope, evaluator, version, run_id], &Record.text?/1),
      @label,
      :eval,
      "a Jobs scope plus bounded evaluator name, version and run ID"
    )
  end

  def validate_erasure!(_, _),
    do: Options.invalid!(@label, :eval, "expected a {jobs_handle, evaluator, version} descriptor")

  @doc """
  Bind a versioned evaluator to the namespace of the job being resolved.
  `policy` is a versioned policy reference for the evaluation tool. The
  evaluator has its own wall-time and reviewer token budget. The same
  scoring options as `ExAgent.Eval.Online.start_link/1` apply, including a
  separate `:content` opt-in for the worker. The reference must match the
  evaluator's name and version. Pass the same `:version` here if the queue
  explicitly sets it. Configure the same budgets at admission and resolution.
  """
  @spec resolve(String.t(), map(), Eval.Evaluator.t(), map(), keyword()) ::
          {:ok, ExAgent.t(), map(), keyword()} | {:error, :unsupported_store_capability}
  def resolve(namespace, ref, evaluator, policy, opts \\ []) do
    opts = Options.validate!(opts, @label, [:version | Online.scoring_options()])
    Online.validate_scoring_options!(opts, @label)

    Options.check!(Record.text?(namespace), @label, :scope, "a bounded identifier")

    Options.check!(
      ref == Online.evaluator_reference!(evaluator, opts, @label),
      @label,
      :evaluator,
      "the evaluator matching the versioned definition"
    )

    if Code.ensure_loaded?(Jobs) do
      tool =
        Tool.new(
          name: "evaluate_terminal",
          takes_ctx: false,
          timeout: opts[:timeout_ms] + 1_000,
          parameters_json_schema: %{
            "type" => "object",
            "properties" => %{"sample" => %{"type" => "object"}},
            "required" => ["sample"],
            "additionalProperties" => false
          },
          call: fn %{"sample" => sample} ->
            if Sample.valid_wire?(sample, namespace, opts[:max_content_bytes]) do
              sample = if opts[:content], do: sample, else: %{sample | "content" => %{}}

              %{
                "grade" => Scoring.evaluate(sample, evaluator, opts),
                "sample" => %{sample | "content" => %{}}
              }
            else
              {:tool_error, "invalid evaluation sample"}
            end
          end
        )

      Jobs.tool(ref, tool, policy)
    else
      {:error, :unsupported_store_capability}
    end
  end

  @doc false
  def validate_grading_backend!(:memory, _scope), do: :ok

  def validate_grading_backend!({:durable, %{__struct__: Jobs, namespace: scope}, expires}, scope) do
    now = System.system_time(:millisecond)

    Options.check!(
      Code.ensure_loaded?(Jobs) and is_integer(expires) and expires > now and
        expires <= now + 4_294_967_295,
      "Eval.Online",
      :grading_backend,
      "a Jobs.Durable handle in the queue's scope and a future expiry"
    )
  end

  def validate_grading_backend!(_, _),
    do:
      Options.invalid!(
        "Eval.Online",
        :grading_backend,
        ":memory or {:durable, jobs, expires_at_ms} in the queue's scope"
      )

  @doc false
  def evaluate(jobs, expires, <<nonce::binary-size(16), _::binary>>, sample, opts) do
    evaluator = opts[:evaluator]
    ref = %{"id" => evaluator.name, "version" => opts[:version]}
    prompt = Jason.encode!(%{"sample" => sample})

    admit = fn ->
      Jobs.start_evaluation(jobs, nonce, expires, ref, prompt,
        request_limit: 2,
        active_time_limit_ms: opts[:timeout_ms] + 10_000
      )
    end

    reservation =
      case Scoring.timed(admit, opts[:timeout_ms]) do
        {:ok, {:ok, _} = result} -> result
        {:ok, {:error, :full}} -> {:discard, :full}
        {:ok, {:error, {:delivery_unconfirmed, _}}} -> await_reservation(jobs, nonce, expires)
        {:exit, _} -> await_reservation(jobs, nonce, expires)
        _ -> {:discard, :job_failed}
      end

    with {:ok, {id, reserved_expiry}} <- reservation,
         {:ok, result} <- await(jobs, id, reserved_expiry) do
      {terminal, grade} = confirmed_grade(result, sample, evaluator)
      {terminal, grade, {jobs, id}}
    else
      {:ok, :export_reserved} -> :export_reserved
      {:discard, _} = discard -> discard
    end
  end

  # With a lost admission reply, even the original ID may be unknown.
  # Read by evaluation identity without submitting another admission.
  defp await_reservation(jobs, nonce, expires) do
    budget = expires - System.system_time(:millisecond)

    if budget <= 0 do
      {:discard, :delivery_unconfirmed}
    else
      case Scoring.timed(fn -> Jobs.evaluation_reservation(jobs, nonce) end, min(budget, 1_000)) do
        {:ok, {:ok, _} = result} ->
          result

        {:ok, {:error, :expired}} ->
          {:discard, :job_failed}

        _ ->
          Process.sleep(100)
          await_reservation(jobs, nonce, expires)
      end
    end
  end

  defp await(jobs, id, expires) do
    budget = expires - System.system_time(:millisecond)

    if budget <= 0 do
      {:discard, :job_failed}
    else
      case Jobs.wait(jobs, id, min(budget, 1_000)) do
        {:ok, %{status: :succeeded, result: result}} ->
          {:ok, result}

        {:ok, %{status: status}} when status in @settled_failures ->
          {:ok, nil}

        {:ok, %{status: status}} when status in @active ->
          wait_again(jobs, id, expires)

        {:ok, %{status: :recovery_required}} ->
          {:discard, :delivery_unconfirmed}

        {:error, reason} when reason in [:timeout, :unavailable] ->
          wait_again(jobs, id, expires)

        _ ->
          {:discard, :job_failed}
      end
    end
  end

  defp wait_again(jobs, id, expires) do
    Process.sleep(100)
    await(jobs, id, expires)
  end

  defp confirmed_grade(result, %{"scope" => scope, "run_id" => id} = sample, evaluator) do
    with true <- is_binary(result),
         {:ok, %{"status" => "succeeded", "content" => %{"grade" => grade, "sample" => original}}} <-
           Jason.decode(result),
         %{"content" => content, "run_id" => ^id} when content == %{} <- original,
         true <- Sample.valid_wire?(original, scope, 0),
         true <- Scoring.valid?(grade) do
      {original, grade}
    else
      _ -> {sample, Scoring.error("job_failed", evaluator)}
    end
  end
end
