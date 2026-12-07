defmodule ExAgent.Coordination.Actors.Inventory do
  @moduledoc false
  alias ExAgent.Options

  def count(runtime), do: Registry.count_select(runtime.registry, spec(runtime, [], true))

  def page(runtime, opts) do
    opts = Options.validate!(opts, "actor inventory", limit: 100, after: nil)
    limit = opts[:limit]
    Options.check!(limit in 1..1000, "actor inventory", :limit, "an integer in 1..1000")
    start = position(runtime, opts[:after])
    watermark = System.unique_integer([:positive, :monotonic])

    last =
      if range_count(runtime, start, watermark) > limit do
        page_end(runtime, start, start, watermark, limit)
      else
        watermark
      end

    rows =
      Registry.select(
        runtime.registry,
        spec(runtime, between(start, last), {{:"$4", :"$2", :"$3", :"$5"}})
      )
      |> Enum.sort()

    {page, overflow} = Enum.split(rows, limit)
    items = Enum.map(page, fn {_, id, pid, callback} -> {id, pid, callback} end)

    cursor =
      cond do
        overflow != [] -> cursor(runtime, elem(List.last(page), 0))
        last < watermark -> cursor(runtime, last)
        true -> nil
      end

    %{items: items, cursor: cursor}
  end

  defp position(_, nil), do: 0

  defp position(%{registry: reg, partition: part}, {reg, part, n}) when is_integer(n) and n > 0,
    do: n

  defp position(_, _),
    do: Options.invalid!("actor inventory", :after, "a cursor for this partition")

  defp cursor(runtime, n), do: {runtime.registry, runtime.partition, n}

  # Registry.select/2 has no limit. Narrow the serial registration range
  # using count_select before transferring rows from ETS to the caller.
  defp page_end(_, _, lo, hi, _) when hi - lo <= 1, do: hi

  defp page_end(runtime, start, lo, hi, limit) do
    mid = div(lo + hi, 2)

    case range_count(runtime, start, mid) do
      ^limit -> mid
      n when n > limit -> page_end(runtime, start, lo, mid, limit)
      _ -> page_end(runtime, start, mid, hi, limit)
    end
  end

  defp range_count(runtime, start, last),
    do: Registry.count_select(runtime.registry, spec(runtime, between(start, last), true))

  defp between(start, last), do: [{:>, :"$4", start}, {:"=<", :"$4", last}]

  defp spec(runtime, guards, body) do
    head = {{:actor, :"$1", :"$2"}, :"$3", %{position: :"$4", callback: :"$5"}}
    [{head, [{:"=:=", :"$1", {:const, runtime.partition}} | guards], [body]}]
  end
end
