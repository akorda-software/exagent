defmodule ExAgent.Continuation.Deferral do
  @moduledoc false
  # Deferred tool calls in an agent (Frame3) execution: the callable ran and its
  # confirmed "deferred" outcome waits for `Continuation.supply_result/4`.
  alias ExAgent.Continuation.{Outcome, Record, Retry}
  alias ExAgent.MCP.Input

  @doc false
  # Open deferrals of a pending execution, in effect-ID order.
  def open(execution), do: with_status(execution, "deferred")

  @doc false
  # External deferrals a cancellation or expiry left unconfirmed.
  def unconfirmed(execution), do: with_status(execution, "unknown")

  def count(execution), do: length(open(execution))

  def open_external?(execution) do
    Enum.any?(open(execution), fn {_, effect} ->
      effect["outcome"]["data"]["kind"] == "external"
    end)
  end

  def hash(%{"outcome" => %{"data" => data}}), do: Record.digest(data)

  def deferred?(effect),
    do:
      is_map(effect) and effect["state"] == "confirmed" and effect["intent"]["kind"] == "tool" and
        is_map(effect["outcome"]) and Outcome.deferred?(effect["outcome"]["data"])

  def mcp_input?(effect) do
    deferred?(effect) and effect["outcome"]["status"] == "deferred" and
      effect["outcome"]["data"]["kind"] == "input" and
      Input.bound?(effect["intent"]["payload"]["mcp_input"])
  end

  def allow_supplied_status(_, status) when status in ~w(denied not_executed), do: :ok

  def allow_supplied_status(effect, _status),
    do: if(mcp_input?(effect), do: {:error, :mcp_input_required}, else: :ok)

  defp with_status(execution, status) do
    for {id, effect} <- Enum.sort(execution["effects"]),
        deferred?(effect),
        effect["outcome"]["status"] == status,
        not Retry.retired?(execution, id),
        do: {id, effect}
  end
end
