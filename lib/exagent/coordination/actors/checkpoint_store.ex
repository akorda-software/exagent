defmodule ExAgent.Coordination.Actors.CheckpointStore do
  @moduledoc stability: :candidate
  @moduledoc """
  A fenced actor checkpoint store backed by `ExAgent.Store`.

  **Stability — Candidate.**

  Set a runtime's `:checkpoint_store` to
  `store({ExAgent.Store.Postgres, MyApp.Repo}, namespace: "my-app")` after
  applying unified migration 2. `store(:ets)` uses the supervised ETS Store.
  A Store already scoped with `ExAgent.Store.scoped/2` keeps its namespace.

  The returned descriptor supplies `load.(key)` and `save.(key, checkpoint)`.
  A load returns `:not_found`, an error, or a v1 checkpoint with opaque
  `:store_fence` metadata. Preserve that field when updating an existing row.
  A save without the field can only create an absent row. A successful save
  returns `:ok`. Read again to obtain the committed revision for a later edit.
  Runtime activation acquires its own writer token after validating the seed.

  ETF is the default. JSON object keys must be unique at every depth.
  Duplicate keys return `{:error, :checkpoint_codec_failed}` before a write
  or a call to the host decoder.
  For JSON pass `codec: {:json, dump, load}`. Each function
  takes one argument and returns `{:ok, value}` or an error. Dump maps the
  entire v1 envelope to a JSON value, and load reconstructs its Elixir shape,
  including calendar tuples. Both sides must agree on this mapping across
  deployments. ETF restore requires all persisted atoms to exist on the node.

      store =
        ExAgent.Coordination.Actors.CheckpointStore.store(
          {ExAgent.Store.Postgres, MyApp.Repo},
          namespace: "orders"
        )

  See [Persist actors on one or more Phoenix replicas](actors.md#persist-actors-on-one-or-more-phoenix-replicas).
  """

  alias ExAgent.{Options, Store}
  alias ExAgent.Coordination.Actors
  alias ExAgent.Store.Format
  alias ExAgent.Tool.JSON

  @type t :: %__MODULE__{load: function(), save: function(), claim: function()}
  @callbacks [load_actor_checkpoint: 2, cas_actor_checkpoint: 5, format_level: 1]
  @enforce_keys [:load, :save, :claim]
  defstruct [:load, :save, :claim]

  @doc "Build the checkpoint descriptor for a supervised ETS or migrated PostgreSQL Store."
  @spec store(term(), keyword()) :: t()
  def store(store, opts \\ []) do
    opts = Options.validate!(opts, "Actors.CheckpointStore.store", [:namespace, :codec])
    codec = Keyword.get(opts, :codec, :etf)

    unless codec == :etf or
             match?({:json, d, l} when is_function(d, 1) and is_function(l, 1), codec),
           do: raise(ArgumentError, "expected :etf or {:json, dump/1, load/1} checkpoint codec")

    store =
      if Keyword.has_key?(opts, :namespace),
        do: Store.scoped(store, opts[:namespace]),
        else: Store.normalize(store)

    {target, ns} =
      case Store.scope_parts(store) do
        {:ok, _scoped, descriptor, ns} -> {descriptor, ns}
        :error -> {store, nil}
      end

    with {mod, _} <- target,
         {:module, ^mod} <- Code.ensure_loaded(mod),
         true <- Enum.all?(@callbacks, fn {f, a} -> function_exported?(mod, f, a) end) do
      %__MODULE__{
        load: fn key -> access(ns, key, &read(target, &1, codec)) end,
        save: fn key, cp -> access(ns, key, &save(target, &1, codec, cp)) end,
        claim: fn key, expected, token ->
          access(ns, key, &cas(target, &1, expected, token, :claim))
        end
      }
    else
      _ -> raise ArgumentError, "the Store must implement actor checkpoint CAS and format_level"
    end
  end

  defp access(ns, {_, _} = key, operation) do
    with :ok <- portable(key) do
      bytes = :erlang.term_to_binary({ns, key}, [:deterministic, {:minor_version, 2}])
      operation.(:crypto.hash(:sha256, bytes))
    end
  catch
    _, _ -> {:error, :checkpoint_store_failed}
  end

  defp access(_, _, _), do: {:error, :invalid_checkpoint_key}

  defp read({mod, config}, key, codec) do
    case mod.load_actor_checkpoint(config, key) do
      {:ok, rev, token, bytes} when is_integer(rev) and rev > 0 and byte_size(token) == 16 ->
        with {:ok, cp} <- decode(bytes, codec),
             :ok <- validate(cp) do
          {:ok, Map.put(cp, :store_fence, {rev, token})}
        end

      :not_found ->
        :not_found

      {:error, _} = error ->
        error

      _ ->
        {:error, :invalid_checkpoint}
    end
  end

  defp save(target, key, codec, cp) when is_map(cp) do
    {fence, cp} = Map.pop(cp, :store_fence, :absent)

    with :ok <- validate(cp),
         {:ok, expected, writer} <- writer(fence),
         {:ok, bytes} <- encode(cp, codec) do
      cas(target, key, expected, writer, bytes)
    end
  end

  defp save(_, _, _, _), do: {:error, :invalid_checkpoint}

  defp writer(:absent), do: {:ok, :absent, :crypto.strong_rand_bytes(16)}
  defp writer({:absent, token}) when byte_size(token) == 16, do: {:ok, :absent, token}

  defp writer({rev, token} = fence) when is_integer(rev) and rev > 0 and byte_size(token) == 16,
    do: {:ok, fence, token}

  defp writer(_), do: {:error, :invalid_checkpoint_fence}

  defp cas({mod, config} = store, key, expected, writer, bytes) do
    with {:ok, level} <- Store.format_level(store),
         :ok <- Format.writable(:actor_checkpoint, 1, level) do
      case mod.cas_actor_checkpoint(config, key, expected, writer, bytes) do
        :ok -> :ok
        {:error, _} = error -> error
        _ -> {:error, :invalid_checkpoint_result}
      end
    end
  end

  defp validate(%{version: version} = cp) do
    with :ok <- Format.read_version(:actor_checkpoint, version, 1),
         :ok <- Actors.validate_checkpoint(cp),
         do: portable(cp)
  end

  defp validate(_), do: {:error, :invalid_checkpoint}

  defp portable(value), do: if(portable?(value), do: :ok, else: {:error, :nonportable_checkpoint})
  defp portable?(v) when is_pid(v) or is_reference(v) or is_port(v) or is_function(v), do: false
  defp portable?([h | t]), do: portable?(h) and portable?(t)
  defp portable?(v) when is_tuple(v), do: v |> Tuple.to_list() |> portable?()
  defp portable?(v) when is_map(v), do: v |> :maps.to_list() |> portable?()
  defp portable?(_), do: true

  defp encode(cp, :etf), do: {:ok, <<1, 0, :erlang.term_to_binary(cp)::binary>>}

  defp encode(cp, {:json, dump, _}) do
    with {:ok, json} <- dump.(cp),
         {:ok, bytes} <- Jason.encode(json, maps: :strict),
         true <- JSON.unique_encoded?(bytes) do
      {:ok, <<1, 1, bytes::binary>>}
    else
      _ -> {:error, :checkpoint_codec_failed}
    end
  catch
    _, _ -> {:error, :checkpoint_codec_failed}
  end

  defp decode(<<1, 0, bytes::binary>>, :etf) do
    case :erlang.binary_to_term(bytes, [:safe, :used]) do
      {cp, size} when size == byte_size(bytes) -> {:ok, cp}
      _ -> {:error, :invalid_checkpoint}
    end
  rescue
    ArgumentError -> {:error, :invalid_checkpoint}
  end

  defp decode(<<1, 1, bytes::binary>>, {:json, _, load}) do
    # Keep Jason's native number decoding, but reject ambiguous object keys
    # before the host receives a map in which one value has already been lost.
    with {:ok, ordered} <- JSON.decode_ordered(bytes),
         {:ok, json} <- JSON.unique_value(ordered),
         {:ok, cp} <- load.(json) do
      {:ok, cp}
    else
      _ -> {:error, :checkpoint_codec_failed}
    end
  catch
    _, _ -> {:error, :checkpoint_codec_failed}
  end

  defp decode(<<1, _, _::binary>>, _), do: {:error, :unsupported_checkpoint_codec}
  defp decode(<<v, _::binary>>, _) when v > 1, do: Format.read_version(:actor_checkpoint, v, 1)
  defp decode(_, _), do: {:error, :invalid_checkpoint}
end
