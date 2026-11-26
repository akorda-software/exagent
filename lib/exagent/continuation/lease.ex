defmodule ExAgent.Continuation.Lease do
  @moduledoc false

  alias ExAgent.Continuation.{Authority, Record}

  @operation "renew_lease"
  @epoch ~w(owner_id attempt_id fence)
  @projection @epoch ++ ~w(version record_id lease_until limit)
  @failure %{expired: :continuation_lease_expired, unconfirmed: :continuation_lease_unconfirmed}

  def limit(execution), do: Authority.minimum(execution["deadline_at"], execution["expires_at"])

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
      Record.timestamp?(p["lease_until"]) and Record.timestamp?(p["lease_ms"]) and
      p["lease_ms"] > 0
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

  def advanced?(p, until_ms),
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

  # One marker per attempt, shared with the scope. Its deadline remains a
  # separate logical bound and is the only one passed to model adapters.
  def live(record) do
    lease = :atomics.new(1, signed: true)
    refresh(lease, record["execution"]["lease_until"])
    {lease, limit(record["execution"])}
  end

  def refresh(lease, until_ms), do: :atomics.put(lease, 1, until_ms)

  def lose({lease, _}, reason) do
    value = if reason in [:lease_expired, :stale_owner, :not_found], do: -1, else: -2
    :atomics.put(lease, 1, value)
  end

  def check(nil), do: :ok

  def check({lease, limit}) do
    until_ms = :atomics.get(lease, 1)
    now = System.system_time(:millisecond)

    cond do
      until_ms == -2 -> {:error, @failure.unconfirmed}
      until_ms == -1 -> {:error, @failure.expired}
      is_integer(limit) and until_ms >= limit and limit <= now -> {:error, :deadline_exceeded}
      until_ms <= now -> {:error, @failure.expired}
      true -> :ok
    end
  end

  def failure?(reason), do: reason in [@failure.expired, @failure.unconfirmed]
end
