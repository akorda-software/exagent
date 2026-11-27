defmodule Example.ReceiptLedger do
  @moduledoc "A local fake for a receipt service that commits before losing its acknowledgement."

  def start_link(_),
    do: Agent.start_link(fn -> %{attempts: 0, receipts: %{}, lookups: []} end)

  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}

  def write(ledger, key, text) when is_binary(key) and is_binary(text) do
    Agent.update(ledger, fn state ->
      %{state | attempts: state.attempts + 1, receipts: Map.put_new(state.receipts, key, text)}
    end)

    raise "Receipt stored, acknowledgement lost"
  end

  def lookup(ledger, key) do
    case Agent.get_and_update(ledger, fn state ->
           {Map.get(state.receipts, key), %{state | lookups: [key | state.lookups]}}
         end) do
      nil -> :unknown
      text -> {:confirmed, %{"status" => "succeeded", "data" => text}}
    end
  end

  def attempts(ledger), do: Agent.get(ledger, & &1.attempts)
  def lookup_keys(ledger), do: Agent.get(ledger, &Enum.reverse(&1.lookups))
end
