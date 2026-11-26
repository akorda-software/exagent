defmodule ExAgent.Continuation.JobAdmission do
  @moduledoc false

  alias ExAgent.Continuation.Record

  @scope_prefix "exagent-jobs-"
  @queue_full_delay_ms 1_000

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

  def error(record, status) do
    case get_in(record, ~w(execution progress job_refusal)) do
      %{"wait_ms" => nil} ->
        "deadline_exceeded"

      %{"wait_ms" => wait} when status == :expired ->
        "deadline_exceeded (#{quota_error(wait)})"

      %{"wait_ms" => wait, "retry_at" => nil} when status in [:running, :recovery_required] ->
        "#{quota_error(wait)}, host recovery required"

      %{"wait_ms" => wait} ->
        quota_error(wait)

      _ when status == :expired ->
        "deadline_exceeded"

      _ ->
        nil
    end
  end

  def valid?(%{"execution" => %{"progress" => %{"job_refusal" => refusal}} = execution} = record) do
    job?(record) and Record.exact?(refusal, ~w(wait_ms retry_at)) and
      ((is_nil(refusal["retry_at"]) and quota_wait?(refusal["wait_ms"])) or
         (initial?(record) and valid_refusal?(execution, refusal["wait_ms"], refusal["retry_at"])))
  end

  def valid?(_), do: true

  defp valid_refusal?(%{"state" => "expired"}, nil, nil), do: true

  defp valid_refusal?(e, wait, at),
    do:
      e["state"] in ~w(ready claimed expired cancelled) and schedulable_quota_wait?(wait) and
        Record.timestamp?(at) and at <= deadline(e)

  defp deadline(e), do: min(e["expires_at"], e["deadline_at"] || e["expires_at"])

  def quota_wait?("unknown"), do: true
  def quota_wait?(wait), do: schedulable_quota_wait?(wait)

  defp schedulable_quota_wait?(wait),
    do: wait in ["infinity", "queue_full"] or Record.timestamp?(wait)

  defp quota_error(ms) when is_integer(ms), do: "rate_limited (#{ms} ms)"
  defp quota_error(wait), do: "rate_limited (#{wait})"
end
