defmodule ExAgent.Chat.Review do
  @moduledoc false

  def pending(%{pending: items}) when is_list(items) do
    for %{kind: kind} = item <- items, kind in [:approval, :deferred] do
      Map.take(item, [:kind, :id, :run_id, :tool, :call_ref, :deferral_kind, :wake_at])
    end
  end

  def pending(_payload), do: []

  def decision(payload), do: Map.take(payload, [:action, :approval_id, :call_ref, :tool])

  def supplied(payload), do: Map.take(payload, [:deferral_id, :call_ref, :tool, :status])
end
