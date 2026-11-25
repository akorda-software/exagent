defmodule ExAgent.Eval.Online.Durable do
  @moduledoc """
  Resolve online evaluators for a host's `ExAgent.Jobs.Durable` worker.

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

  @doc """
  Bind a versioned evaluator to the namespace of the job being resolved.
  `policy` is a versioned policy reference for the evaluation tool. The
  evaluator has its own wall-time and reviewer token budget. The same
  scoring options as `ExAgent.Eval.Online.start_link/1` apply, including a
  separate `:content` opt-in for the worker. Configure the same budgets at
  admission and resolution.
  """
  @spec resolve(String.t(), map(), Eval.Evaluator.t(), map(), keyword()) ::
          {:ok, ExAgent.t(), map(), keyword()} | {:error, :unsupported_store_capability}
  def resolve(namespace, ref, evaluator, policy, opts \\ []) do
    opts = Options.validate!(opts, @label, Online.scoring_options())
    Online.validate_scoring_options!(opts, @label)

    Options.check!(Record.text?(namespace), @label, :scope, "a bounded identifier")

    Options.check!(
      Record.reference?(ref) and Eval.valid_evaluator?(evaluator) and ref["id"] == evaluator.name,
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
  def validate_delivery!(:memory, _scope), do: :ok

  def validate_delivery!({:durable, %{__struct__: Jobs, namespace: scope}, expires}, scope) do
    now = System.system_time(:millisecond)

    Options.check!(
      Code.ensure_loaded?(Jobs) and is_integer(expires) and expires > now and
        expires <= now + 4_294_967_295,
      "Eval.Online",
      :delivery,
      "a Jobs.Durable handle in the queue's scope and a fixed future expiry"
    )
  end

  def validate_delivery!(_, _),
    do: Options.invalid!("Eval.Online", :delivery, ":memory or {:durable, jobs, expires_at_ms}")

  @doc false
  def evaluate(jobs, expires, <<nonce::binary-size(16), _::binary>>, sample, opts) do
    evaluator = opts[:evaluator]
    ref = %{"id" => evaluator.name, "version" => opts[:version]}
    id = Jobs.stable_id(nonce, expires)
    prompt = Jason.encode!(%{"sample" => sample})

    admitted =
      Scoring.timed(
        fn ->
          Jobs.start_bounded(jobs, id, ref, prompt,
            request_limit: 2,
            active_time_limit_ms: opts[:timeout_ms] + 10_000
          )
        end,
        opts[:timeout_ms]
      )

    result =
      case admitted do
        {:ok, {:ok, ^id}} -> await(jobs, id, expires, false)
        {:ok, {:error, :conflict}} -> await(jobs, id, expires, false)
        {:ok, {:error, {:delivery_unconfirmed, ^id}}} -> await(jobs, id, expires, true)
        {:exit, _} -> await(jobs, id, expires, true)
        {:ok, {:error, :full}} -> {:discard, :full}
        _ -> {:discard, :job_failed}
      end

    case result do
      {:ok, result} ->
        {terminal, grade} = confirmed_grade(result, sample, evaluator)
        {terminal, grade, {jobs, id}}

      {:discard, _} = discard ->
        discard
    end
  end

  defp await(jobs, id, expires, uncertain?) do
    budget = expires - System.system_time(:millisecond)

    if budget <= 0 do
      {:discard, if(uncertain?, do: :delivery_unconfirmed, else: :job_failed)}
    else
      case Jobs.wait(jobs, id, min(budget, 1_000)) do
        {:ok, %{status: :succeeded, result: result}} ->
          {:ok, result}

        {:ok, %{status: status}} when status in @settled_failures ->
          {:ok, nil}

        {:ok, %{status: status}} when status in @active ->
          wait_again(jobs, id, expires, false)

        {:ok, %{status: :recovery_required}} ->
          {:discard, :delivery_unconfirmed}

        {:error, reason}
        when reason in [:timeout, :unavailable] or
               (reason == :not_found and uncertain?) ->
          wait_again(jobs, id, expires, uncertain?)

        _ ->
          {:discard, :job_failed}
      end
    end
  end

  defp wait_again(jobs, id, expires, uncertain?) do
    Process.sleep(100)
    await(jobs, id, expires, uncertain?)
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
