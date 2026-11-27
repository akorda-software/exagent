defmodule ExAgent.Store.ETS.FollowUps do
  @moduledoc false

  alias ExAgent.Store.FollowUps

  def access(table, namespace, {:schedule, row, max_pending, delays}, now) do
    case find(table, namespace, row.id) do
      {:ok, ^row} ->
        {:ok, row}

      {:ok, _} ->
        {:error, :follow_up_conflict}

      {:error, :not_found} ->
        with :ok <- FollowUps.check_time(row.retry_at, now, delays),
             true <-
               length(list(table, row.subject)) < max_pending or {:error, :follow_up_limit} do
          :ets.insert(table, [
            {{:follow_up, row.subject, row.id}, row},
            {{:follow_up_ref, namespace, row.id}, row.subject},
            {{:follow_up_due, namespace, row.retry_at, row.id}, row.subject}
          ])

          {:ok, row}
        end
    end
  end

  def access(table, _namespace, {:list, subject}, _now),
    do: {:ok, Enum.sort_by(list(table, subject), &FollowUps.position/1)}

  def access(table, namespace, {:find, id}, _now), do: find(table, namespace, id)

  def access(table, namespace, {:cancel, subject, id}, _now) do
    case get(table, subject, id) do
      nil ->
        {:ok, false}

      row ->
        delete(table, namespace, row)
        {:ok, true}
    end
  end

  def access(table, namespace, {:cancel_all, subject}, _now) do
    rows = list(table, subject)
    Enum.each(rows, &delete(table, namespace, &1))
    {:ok, length(rows)}
  end

  def access(table, namespace, {:due, cursor, limit}, now) do
    {at, id} = cursor || {-1, ""}
    rows = due(table, namespace, {:follow_up_due, namespace, at, id}, now, limit + 1)
    {:ok, FollowUps.page(rows, limit)}
  end

  def consume(_table, _namespace, _subject, nil, _now), do: :ok

  def consume(table, namespace, subject, {:cancel, id}, now) do
    {:ok, _} = access(table, namespace, {:cancel, subject, id}, now)
    :ok
  end

  def consume(table, namespace, subject, {:start, id}, now) do
    case get(table, subject, id) do
      %{retry_at: at} = row when at <= now -> delete(table, namespace, row)
      _ -> {:error, :follow_up_not_pending}
    end
  end

  def inventory(table, documents) do
    for {{_, :agent, _}, {:agent, subject}} <- documents,
        row <- list(table, subject),
        do: {:job, row.id}
  end

  def erase(table, namespace, documents) do
    ids =
      for {{_, :agent, _}, {:agent, subject}} <- documents, row <- list(table, subject) do
        :ok = delete(table, namespace, row)
        row.id
      end

    Enum.sort(ids)
  end

  defp find(table, namespace, id) do
    subject = :ets.lookup_element(table, {:follow_up_ref, namespace, id}, 2, nil)
    if row = get(table, subject, id), do: {:ok, row}, else: {:error, :not_found}
  end

  defp get(table, subject, id),
    do: :ets.lookup_element(table, {:follow_up, subject, id}, 2, nil)

  defp list(table, subject) do
    for {_, row} <- :ets.match_object(table, {{:follow_up, subject, :_}, :_}), do: row
  end

  defp delete(table, namespace, row) do
    :ets.delete(table, {:follow_up, row.subject, row.id})
    :ets.delete(table, {:follow_up_ref, namespace, row.id})
    :ets.delete(table, {:follow_up_due, namespace, row.retry_at, row.id})
    :ok
  end

  defp due(_table, _namespace, _key, _now, 0), do: []

  defp due(table, namespace, key, now, remaining) do
    case :ets.next(table, key) do
      {:follow_up_due, ^namespace, at, id} = next when at <= now ->
        subject = :ets.lookup_element(table, next, 2)
        [get(table, subject, id) | due(table, namespace, next, now, remaining - 1)]

      _ ->
        []
    end
  end
end
