defmodule ExAgent.Store.ETS.Admissions do
  @moduledoc false
  alias ExAgent.Continuation.Record
  alias ExAgent.Server.Admission

  # All receipt reads and writes use the Store owner. The expiry index contains
  # keys only. A cancellation reads one receipt and visits only expired keys.
  def access(table, {:admission, scope} = physical, key, action, clock \\ &clock/0) do
    if Admission.valid_request?(key, action) do
      case :ets.lookup(table, physical) do
        [] ->
          indexed(table, scope, 0, key, action, clock)

        [{^physical, {:indexed, ^scope, floor}}] ->
          if Record.timestamp?(floor),
            do: indexed(table, scope, floor, key, action, clock),
            else: {:error, :invalid_record}

        [{^physical, bytes}] when is_binary(bytes) ->
          legacy(table, scope, bytes, key, action, clock)

        _ ->
          {:error, :invalid_record}
      end
    else
      {:error, :invalid_command}
    end
  end

  defp clock, do: System.system_time(:millisecond)

  def erase(table, scope) do
    :ets.delete(table, {:admission, scope})
    :ets.match_delete(table, {{:admission_receipt, scope, :_}, :_, :_})
    :ets.match_delete(table, {{:admission_expiry, scope, :_, :_}})
    :ok
  end

  defp legacy(table, scope, bytes, key, action, clock) do
    case Admission.decode_state(bytes, scope) do
      {:ok, {:legacy, journal}} ->
        case Admission.apply_action(journal, key, action, clock.()) do
          {reply, ^journal} ->
            reply

          {reply, next} ->
            write(table, scope, next["floor"], Map.to_list(next["entries"]))
            reply
        end

      _ ->
        {:error, :invalid_record}
    end
  end

  defp indexed(table, scope, floor, {_, digest} = key, action, clock) do
    with {:ok, row} <- lookup(table, scope, digest) do
      group = Admission.approval_group(action)
      count_live = fn cutoff -> count_live(table, scope, cutoff, group) end

      case Admission.evaluate(key, action, clock.(), floor, row, count_live) do
        {reply, :keep} ->
          reply

        {reply, {:commit, next_floor, receipt}} ->
          write(table, scope, next_floor, if(receipt, do: [{digest, receipt}], else: []))
          reply
      end
    end
  end

  defp count_live(table, scope, cutoff, nil) do
    pattern = {{:admission_expiry, scope, :"$1", :_}}
    {:ok, :ets.select_count(table, [{pattern, [{:>, :"$1", cutoff}], [true]}])}
  end

  defp count_live(table, scope, cutoff, group) do
    {:ok, total} = count_live(table, scope, cutoff, nil)
    pattern = {{:admission_receipt, scope, :_}, :"$1", %{"run_id" => group}}
    principal = :ets.select_count(table, [{pattern, [{:>, :"$1", cutoff}], [true]}])
    {:ok, {total, principal}}
  end

  defp lookup(table, scope, digest) do
    key = {:admission_receipt, scope, digest}

    case :ets.lookup(table, key) do
      [] -> {:ok, nil}
      [{^key, expires, row}] -> Admission.validate_receipt(row, expires)
      _ -> {:error, :invalid_record}
    end
  end

  defp write(table, scope, floor, receipts) do
    prune(table, scope, floor)

    :ets.insert(table, [
      {{:admission, scope}, {:indexed, scope, floor}} | objects(scope, receipts)
    ])
  end

  defp objects(scope, receipts) do
    Enum.flat_map(receipts, fn {digest, %{"expires" => expires} = row} ->
      [
        {{:admission_receipt, scope, digest}, expires, row},
        {{:admission_expiry, scope, expires, digest}}
      ]
    end)
  end

  defp prune(table, scope, floor) do
    case :ets.next(table, {:admission_expiry, scope, -1, ""}) do
      {:admission_expiry, ^scope, expires, digest} = key when expires <= floor ->
        :ets.delete(table, {:admission_receipt, scope, digest})
        :ets.delete(table, key)
        prune(table, scope, floor)

      _ ->
        :ok
    end
  end
end
