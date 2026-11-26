defmodule ExAgent.Continuation.JobAdmission do
  @moduledoc false

  alias ExAgent.ErrorProjection
  alias ExAgent.Continuation.Record

  @scope_prefix "exagent-jobs-"
  @queue_full_delay_ms 1_000
  @migration_required {:rate_limiter_migration_required, 1}
  @quota_schema_missing %{"reason" => "rate_limiter_migration_required", "version" => 1}

  def scope(digest), do: @scope_prefix <> digest

  def job?(%{
        "key" => [@scope_prefix <> _, "agent", "job_" <> _],
        "execution" => %{"expires_at" => expiry}
      }),
      do: is_integer(expiry)

  def job?(_), do: false

  def initial?(
        %{
          "execution" => %{
            "effects" => effects,
            "progress" => %{
              "runtime" => %{
                "frame_version" => 3,
                "cursor" => "request",
                "run_step" => 0,
                "model_request_id" => nil
              }
            }
          }
        } = record
      )
      when effects == %{},
      do: job?(record)

  def initial?(_), do: false

  def refusal({:rate_limited, _, ms}) when is_integer(ms) and ms >= 0,
    do: if(Record.timestamp?(ms), do: ms, else: "infinity")

  def refusal({:rate_limited, _, wait}) when wait in [:infinity, :queue_full, :unknown],
    do: Atom.to_string(wait)

  def refusal(:deadline_exceeded), do: "deadline_exceeded"
  def refusal(@migration_required), do: @quota_schema_missing
  def refusal(_), do: nil

  def refusal?("deadline_exceeded"), do: true
  def refusal?(wait), do: schedulable_quota_wait?(wait)

  def settle(record, progress, refusal, now) do
    deadline = deadline(record["execution"])
    wait = if refusal != "deadline_exceeded", do: refusal
    exhausted? = get_in(progress, ~w(active_budget remaining_ms)) == 0

    if is_nil(wait) or now >= deadline or exhausted? do
      {"expired", %{"wait_ms" => wait, "retry_at" => nil}}
    else
      retry_at =
        case wait do
          "infinity" -> deadline
          "queue_full" -> min(deadline, now + @queue_full_delay_ms)
          ms -> min(deadline, now + ms)
        end

      # A release uses one receipt. The next claim needs one of its own
      # and reserves two for cleanup. Keep expiry possible at journal capacity.
      retry_at = if Record.remaining_receipts(record) >= 4, do: retry_at, else: deadline

      {"ready", %{"wait_ms" => wait, "retry_at" => retry_at}}
    end
  end

  def retry_at(record), do: get_in(record, ~w(execution progress job_refusal retry_at))

  def hold?(refusal), do: refusal === @quota_schema_missing or quota_wait?(refusal)

  def hold(refusal) when refusal === @quota_schema_missing, do: refusal
  def hold(wait), do: %{"wait_ms" => wait, "retry_at" => nil}

  # A recovered claim can still show the previous refusal until a new intent.
  # Only the receipt of the current attempt proves that this delivery is held.
  def confirmed_hold?(%{"execution" => %{"run_id" => run}, "receipts" => receipts}) do
    latest =
      receipts
      |> Map.values()
      |> Enum.filter(&(&1["run_id"] == run and &1["operation"] in ~w(claim job_hold_request)))
      |> Enum.max_by(& &1["revision"], fn -> nil end)

    match?(%{"operation" => "job_hold_request"}, latest)
  end

  def diagnostics(record, status) do
    case get_in(record, ~w(execution progress job_refusal)) do
      @quota_schema_missing ->
        {ErrorProjection.diagnostic(@migration_required),
         refusal_error("rate_limiter_migration_required (version 1)", status, nil)}

      %{"wait_ms" => nil} ->
        deadline_diagnostic()

      %{"wait_ms" => wait, "retry_at" => at} ->
        {%{type: "rate_limited", wait_ms: wait_value(wait)},
         refusal_error(quota_error(wait), status, at)}

      _ when status == :expired ->
        deadline_diagnostic()

      _ ->
        {nil, nil}
    end
  end

  def valid?(%{"execution" => %{"progress" => %{"job_refusal" => refusal}} = execution} = record) do
    job?(record) and valid_refusal?(refusal, record, execution)
  end

  def valid?(_), do: true

  defp valid_refusal?(refusal, _, _) when refusal === @quota_schema_missing, do: true

  defp valid_refusal?(%{"wait_ms" => wait, "retry_at" => at} = refusal, record, execution)
       when map_size(refusal) == 2 do
    (is_nil(at) and quota_wait?(wait)) or
      (initial?(record) and valid_schedule?(execution, wait, at))
  end

  defp valid_refusal?(_, _, _), do: false

  defp valid_schedule?(%{"state" => "expired"}, nil, nil), do: true

  defp valid_schedule?(e, wait, at),
    do:
      e["state"] in ~w(ready claimed expired cancelled) and schedulable_quota_wait?(wait) and
        Record.timestamp?(at) and at <= deadline(e)

  defp deadline(e), do: min(e["expires_at"], e["deadline_at"] || e["expires_at"])

  defp quota_wait?("unknown"), do: true
  defp quota_wait?(wait), do: schedulable_quota_wait?(wait)

  defp schedulable_quota_wait?(wait),
    do: wait in ["infinity", "queue_full"] or Record.timestamp?(wait)

  defp quota_error(ms) when is_integer(ms), do: "rate_limited (#{ms} ms)"
  defp quota_error(wait), do: "rate_limited (#{wait})"

  defp wait_value("infinity"), do: :infinity
  defp wait_value("queue_full"), do: :queue_full
  defp wait_value("unknown"), do: :unknown
  defp wait_value(ms), do: ms

  defp deadline_diagnostic,
    do: {ErrorProjection.diagnostic(:deadline_exceeded), "deadline_exceeded"}

  defp refusal_error(error, :expired, _), do: "deadline_exceeded (#{error})"

  defp refusal_error(error, status, nil) when status in [:running, :recovery_required],
    do: "#{error}, host recovery required"

  defp refusal_error(error, _, _), do: error
end
