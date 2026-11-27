defmodule ExAgent.Retention.Forks do
  @moduledoc false

  alias ExAgent.RuntimeIdentity
  alias ExAgent.Retention.{Inventory, Subject}

  @limit 64

  def marker({:family, marker, _, _, _}), do: marker
  def marker({:erased_family, marker, _}), do: marker
  def marker(marker), do: marker

  def replace({:family, _, root, generation, children}, marker),
    do: {:family, marker, root, generation, children}

  def replace({:erased_family, _, generation}, {:sealed, _, _} = marker),
    do: {:erased_family, marker, generation}

  def replace(_, marker), do: marker

  def finish({:family, _, _, generation, _}, marker, :deleted),
    do: {:erased_family, marker, generation}

  def finish(raw, marker, _), do: replace(raw, marker)

  def children({:family, _, _, _, children}), do: children
  def children(_), do: []

  def add({:family, marker, root, generation, children}, root, id) do
    if length(children) < @limit,
      do: {:ok, {:family, marker, root, generation, children ++ [id]}},
      else: {:error, :fork_limit}
  end

  def add(_, root, id) do
    generation = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    {:ok, {:family, :open, root, generation, [id]}}
  end

  def link({:family, _, root, generation, _}), do: {:fork, Subject.key(root), generation}

  def generation({:family, _, _, generation, _}), do: generation

  def remove({:family, :open, root, generation, children}, id, expected)
      when expected in [:current, generation] do
    case List.delete(children, id) do
      ^children -> {:error, :not_a_fork}
      [] -> {:ok, :open}
      remaining -> {:ok, {:family, :open, root, generation, remaining}}
    end
  end

  def remove({:family, :open, _, _, _}, _, _), do: {:error, :fork_changed}
  def remove(_, _, _), do: {:error, :not_a_fork}

  def empty_destination?({:family, _, _, _, _}), do: {:error, :destination_exists}
  def empty_destination?(_), do: :ok

  # An erased family keeps a generation and hashed marker references. After
  # that seal expires, any member can be reused as an independent subject.
  def resolve({:fork, hash, generation}, _, id, fetch) do
    with {:ok, {root, phase}} <- fetch.({:hash, hash}) do
      case root do
        {:family, _, physical, ^generation, children} ->
          if id in children,
            do: {:ok, {physical, root, phase}},
            else: {:error, :invalid_retention_marker}

        {:erased_family, _, ^generation} when phase != :open ->
          {:ok, {{:hash, hash}, root, phase}}

        _ ->
          {:ok, {id, :open, :open}}
      end
    end
  end

  def resolve({:erased_family, _, _}, :open, id, _fetch), do: {:ok, {id, :open, :open}}
  def resolve(raw, phase, id, _fetch), do: {:ok, {id, raw, phase}}

  def fork?({:family, _, root, _, _}, id), do: root != id
  def fork?(_, _), do: false

  def check_kind({:family, _, _, _, _}, {_, kind, _}) when kind != :agent,
    do: {:error, :subject_kind_mismatch}

  def check_kind({:erased_family, _, _}, {_, kind, _}) when kind != :agent,
    do: {:error, :subject_kind_mismatch}

  def check_kind(_, _), do: :ok

  defp same_namespace?(a, b) do
    with {:ok, {namespace, :agent, _}} <- RuntimeIdentity.decode(a),
         {:ok, {^namespace, :agent, _}} <- RuntimeIdentity.decode(b),
         do: true,
         else: (_ -> false)
  end

  def family?(root, ids) do
    is_list(ids) and length(ids) in 1..@limit and length(Enum.uniq(ids)) == length(ids) and
      Enum.all?(ids, &(is_binary(&1) and &1 != root and same_namespace?(root, &1)))
  end

  def documents(namespace, root, raw) do
    Enum.map([root | children(raw)], fn physical ->
      {:ok, {^namespace, :agent, id}} = RuntimeIdentity.decode(physical)
      {{namespace, :agent, id}, {:agent, physical}}
    end)
  end

  def documents({namespace, _, _} = key, physical, root, raw) do
    if children(raw) == [], do: [{key, physical}], else: documents(namespace, root, raw)
  end

  def owners(info, _, _, []), do: info

  def owners(info, namespace, root, children) do
    ids =
      Enum.map([root | children], fn physical ->
        {:ok, {^namespace, :agent, id}} = RuntimeIdentity.decode(physical)
        id
      end)

    Map.put(info, :members, ids)
  end

  def inventory(documents, read) do
    family? = length(documents) > 1

    with {:ok, items} <-
           fold(documents, [], fn key, {_, id} = physical, items ->
             with {:ok, bytes} <- read.(physical),
                  {:ok, entries} <- Subject.read_inventory(bytes, key, id) do
               {_, _, member} = key

               items =
                 if family? and is_binary(bytes),
                   do: [{:conversation, member} | items],
                   else: items

               {:ok, entries ++ items}
             end
           end) do
      {:ok, items |> Enum.uniq() |> Enum.sort()}
    end
  end

  def erasure(documents, read) do
    with {:ok, {outcome, phase, copies, present?}} <-
           fold(documents, {:deleted, :sealed, [], false}, fn key, {_, id} = physical, acc ->
             with {:ok, bytes} <- read.(physical),
                  {:ok, data} <- Subject.read(bytes, key, id) do
               {outcome, phase} = decision(acc, Subject.erasure(data))

               {:ok,
                {outcome, phase, Inventory.provider_copies(data) ++ elem(acc, 2),
                 elem(acc, 3) or not is_nil(data)}}
             end
           end) do
      {:ok, {outcome, phase, copies |> Enum.uniq() |> Enum.sort(), present?}}
    end
  end

  defp decision({_, :closing, _, _}, _), do: {{:retained, :active_claim}, :closing}
  defp decision(_, {_, :closing} = next), do: next
  defp decision({:deleted, _, _, _}, next), do: next
  defp decision({outcome, phase, _, _}, _), do: {outcome, phase}

  defp fold(documents, acc, fun) do
    Enum.reduce_while(documents, {:ok, acc}, fn {key, physical}, {:ok, state} ->
      case fun.(key, physical, state) do
        {:ok, _} = result -> {:cont, result}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end
end
