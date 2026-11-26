defmodule ExAgent.Continuation.Lease do
  @moduledoc false

  alias ExAgent.Continuation.{Authority, Record}

  @operation "renew_lease"
  @epoch ~w(owner_id attempt_id fence)
  @projection @epoch ++ ~w(version record_id lease_until limit)
  @failure %{expired: :continuation_lease_expired, unconfirmed: :continuation_lease_unconfirmed}
  @capped 1
  @expired 2
  @unconfirmed 3

  defstruct [:marker, :limit, :deadline]

  def limit(execution), do: Authority.minimum(execution["deadline_at"], execution["expires_at"])

  def duration?(ms), do: Record.timestamp?(ms) and ms > 0

  def claim_until(payload, execution, now) do
    until_ms = payload["lease_until"] || now + payload["lease_ms"]
    Authority.minimum(until_ms, limit(execution))
  end

  def acknowledgement(until_ms, now),
    do: %{lease_until: until_ms, lease_remaining_ms: until_ms - now}

  def deadline_reached?(execution, now) do
    limit = limit(execution)
    is_integer(limit) and limit <= now and execution["lease_until"] >= limit
  end

  def project(%{"record_id" => id, "execution" => %{"state" => "claimed"} = execution}) do
    Map.merge(Map.take(execution, @epoch), %{
      "version" => 1,
      "record_id" => id,
      "lease_until" => execution["lease_until"],
      "limit" => limit(execution)
    })
  end

  def project(_), do: nil

  def put_until(record, until_ms), do: put_in(record, ["execution", "lease_until"], until_ms)

  def overlay(record, nil), do: {:ok, record}

  def overlay(record, bytes) do
    with %{"lease_until" => base, "limit" => limit} = original <- project(record),
         {:ok, %{"lease_until" => extended} = stored} <- Jason.decode(bytes),
         true <- %{original | "lease_until" => extended} === stored,
         true <- Record.timestamp?(extended) and extended >= base,
         true <- is_nil(limit) or extended <= limit do
      {:ok, put_until(record, extended)}
    else
      _ -> {:error, :invalid_record}
    end
  end

  def command(record, duration) do
    payload =
      record["execution"]
      |> Map.take(@epoch ++ ["lease_until"])
      |> Map.put("lease_ms", duration)

    ExAgent.Continuation.Checkpoint.runtime_command(record["record_id"], @operation, payload)
  end

  def request?(p) do
    Record.exact?(p, @epoch ++ ~w(lease_until lease_ms)) and epoch?(p) and
      Record.timestamp?(p["lease_until"]) and duration?(p["lease_ms"])
  end

  # The backend invokes this under the lock that orders recovery and renewal.
  # The horizon itself participates in the CAS. The epoch changes on reclaim.
  def extend(nil, _, _), do: {:error, :stale_owner}

  def extend(current, %{"record_id" => id, "payload" => p}, now) do
    old = current["lease_until"]
    limit = current["limit"]

    cond do
      not request?(p) ->
        {:error, :invalid_command}

      not projection?(current) ->
        {:error, :invalid_record}

      current["record_id"] != id or Map.take(current, @epoch) !== Map.take(p, @epoch) ->
        {:error, :stale_owner}

      old <= now or (is_integer(limit) and limit <= now) ->
        {:error, :lease_expired}

      old !== p["lease_until"] ->
        {:error, :conflict}

      true ->
        until_ms = Authority.minimum(now + p["lease_ms"], limit)

        if advanced?(p, until_ms),
          do: {:ok, until_ms},
          else: {:error, :lease_not_extended}
    end
  end

  def renewed?(p, %{lease_until: until_ms, lease_remaining_ms: remaining})
      when is_integer(until_ms) do
    duration?(remaining) and remaining <= p["lease_ms"] and
      Record.timestamp?(until_ms - remaining) and until_ms - remaining < p["lease_until"] and
      advanced?(p, until_ms)
  end

  def renewed?(_, _), do: false

  defp advanced?(p, until_ms),
    do:
      Record.timestamp?(until_ms) and until_ms > p["lease_until"] and
        until_ms - p["lease_until"] < p["lease_ms"]

  defp projection?(p) do
    Record.exact?(p, @projection) and p["version"] === 1 and Record.text?(p["record_id"]) and
      epoch?(p) and Record.timestamp?(p["lease_until"]) and Record.nullable_timestamp?(p["limit"])
  end

  defp epoch?(p),
    do:
      Record.text?(p["owner_id"]) and Record.text?(p["attempt_id"]) and
        Record.positive?(p["fence"])

  # The Store sampled its clock after we sent the command. Anchor the
  # remaining time at send so waiting for a lock, commit or ACK costs time.
  def live(record, grant, sent_at) do
    limit = limit(record["execution"])
    deadline = if limit, do: local_until(sent_at, limit - record["updated_at"])
    lease = %__MODULE__{marker: :atomics.new(2, signed: true), limit: limit, deadline: deadline}
    refresh(lease, grant, sent_at)
    lease
  end

  def refresh(lease, grant, sent_at) do
    local = Authority.minimum(local_until(sent_at, grant.lease_remaining_ms), lease.deadline)
    capped = grant.lease_until === lease.limit or local === lease.deadline
    :atomics.put(lease.marker, 1, local)
    :atomics.put(lease.marker, 2, if(capped, do: @capped, else: 0))
  end

  # Both clocks report whole milliseconds and the backend can round down.
  defp local_until(sent_at, remaining), do: sent_at + remaining - 1

  def remaining(lease),
    do: :atomics.get(lease.marker, 1) - System.monotonic_time(:millisecond)

  def lose(lease, reason) do
    value =
      if reason in [:lease_expired, :stale_owner, :not_found], do: @expired, else: @unconfirmed

    :atomics.put(lease.marker, 2, value)
  end

  def check(nil), do: :ok

  def check(lease) do
    status = :atomics.get(lease.marker, 2)

    cond do
      status == @unconfirmed -> {:error, @failure.unconfirmed}
      status == @expired -> {:error, @failure.expired}
      remaining(lease) > 0 -> :ok
      status == @capped -> {:error, :deadline_exceeded}
      true -> {:error, @failure.expired}
    end
  end

  def failure?(reason), do: reason in [@failure.expired, @failure.unconfirmed]
end
