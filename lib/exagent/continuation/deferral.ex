defmodule ExAgent.Continuation.Deferral do
  @moduledoc false
  # Deferred tool calls in an agent (Frame3) execution: the callable ran and its
  # confirmed "deferred" outcome waits for `Continuation.supply_result/4`.
  alias ExAgent.Continuation.{Outcome, Record, Retry}
  alias ExAgent.Continuation.Frame
  alias ExAgent.MCP.Input
  alias ExAgent.Message.Part.ToolReturn
  alias ExAgent.{Retention, Store, Tool}

  def preflight_tools(store, tools) do
    if Enum.any?(tools, & &1.requires_deferral),
      do: preflight_timer_schema(store),
      else: :ok
  end

  def preflight_tool(store, %Tool{requires_deferral: true}), do: preflight_timer_schema(store)
  def preflight_tool(_, _), do: :ok

  defp preflight_timer_schema(%Store.Scope{store: {Store.Postgres, config}}),
    do: Store.protect(fn -> Store.Postgres.check_timer_schema(config) end, :save)

  defp preflight_timer_schema(_), do: :ok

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

  def next_timer(%{"state" => "pending"} = execution) do
    execution
    |> open()
    |> Enum.flat_map(fn {id, effect} ->
      case wake_at(effect) do
        nil -> []
        at -> [{at, id, effect}]
      end
    end)
    |> Enum.min(fn -> nil end)
  end

  def next_timer(_), do: nil

  def wake_at(%{
        "outcome" => %{"status" => "deferred", "data" => %{"kind" => "timer", "wake_at" => at}}
      }),
      do: at

  def wake_at(_), do: nil

  def allow_supply(effect, now, source) when source in [:host, :reconcile] do
    case wake_at(effect) do
      at when is_integer(at) and at <= now -> {:error, :timer_due}
      _ -> :ok
    end
  end

  def allow_supply(effect, now, :timer) do
    case wake_at(effect) do
      at when is_integer(at) and at <= now -> :ok
      at when is_integer(at) -> {:error, :timer_not_due}
      _ -> {:error, :decision_conflict}
    end
  end

  # Derive the payload from the stored intent and the value. A retry of a host
  # operation sends identical bytes even if other inbox entries have changed.
  def supplied_payload(record, effect_id, hash, status, content) do
    intent = record["execution"]["effects"][effect_id]["intent"]
    node = Frame.node(record["execution"]["progress"]["runtime"], intent["payload"]["run_id"])

    part = %ToolReturn{
      tool_name: intent["payload"]["tool_name"],
      tool_call_id: intent["call_id"],
      status: status,
      content: content
    }

    {part, _, _} = Retention.tool_outcome({part, false, nil}, node["tool_return_bytes"])
    {:ok, outcome} = Outcome.supplied(part, hash)

    {:ok,
     %{
       "effect_id" => effect_id,
       "deferred_hash" => hash,
       "outcome" => outcome,
       "result" => Outcome.encode(part)
     }, part, intent}
  rescue
    _ -> {:error, :stale_request}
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
