defmodule ExAgent.ActorsCheckpointStoreTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Coordination.Actors, Store, TestRepo}
  alias ExAgent.Coordination.Actors.CheckpointStore

  defmodule Repo do
    use Ecto.Repo, otp_app: :exagent, adapter: Ecto.Adapters.Postgres
  end

  defmodule Migration do
    use Ecto.Migration
    def up, do: ExAgent.Migration.up(version: 2)
    def down, do: ExAgent.Migration.down(version: 1)
  end

  defmodule Handler do
    @behaviour ExAgent.Coordination.Actor
    def init(value), do: value
    def handle_signal(:set, value, _), do: {value, []}

    def handle_signal(:recovered, %{from: :checkpoint}, %{feed: true} = data),
      do: {Map.put(data, :restored, true), [{:start_source, :feed, :feed, __MODULE__, 0}]}

    def handle_signal(:pause_feed, _, data), do: {data, [{:stop_source, :feed}]}
    def handle_signal(_, _, data), do: {data, []}
  end

  defmodule LostAck do
    defdelegate format_level(table), to: Store.ETS
    defdelegate load_actor_checkpoint(table, key), to: Store.ETS

    def cas_actor_checkpoint(table, key, expected, writer, body) do
      with :ok <- Store.ETS.cas_actor_checkpoint(table, key, expected, writer, body),
           do: {:error, :unknown}
    end
  end

  setup context do
    if context[:postgres] do
      schema = "actor_checkpoint_#{System.unique_integer([:positive])}"
      TestRepo.query!("CREATE SCHEMA #{schema}")
      on_exit(fn -> TestRepo.query!("DROP SCHEMA #{schema} CASCADE") end)

      opts =
        Keyword.take(TestRepo.config(), [
          :socket_dir,
          :hostname,
          :port,
          :database,
          :username,
          :password
        ])

      start_supervised!({Repo, opts ++ [log: false, parameters: [search_path: schema]]})
      :ok = Ecto.Migrator.up(Repo, 2, Migration, log: false)
      %{descriptor: {Store.Postgres, Repo}}
    else
      start_supervised!({Store.ETS, name: __MODULE__.Table})
      %{descriptor: {Store.ETS, __MODULE__.Table}}
    end
  end

  defp runtime(store, number, opts \\ []) do
    {registry, supervisor} =
      if number == 1, do: {__MODULE__.R1, __MODULE__.S1}, else: {__MODULE__.R2, __MODULE__.S2}

    rt =
      struct!(
        Actors,
        [
          registry: registry,
          supervisor: supervisor,
          checkpoint_store: store,
          next_fire: fn _, _ -> {:ok, 60_000} end
        ] ++ opts
      )

    start_supervised!({Actors, rt})
    rt
  end

  defp checkpoint(data), do: %{version: 1, data: data, calendar: []}

  defp count({Store.ETS, table}),
    do: :ets.select_count(table, [{{{:actor_checkpoint, :_}, :_, :_, :_}, [], [true]}])

  defp count({Store.Postgres, repo}),
    do: repo.query!("SELECT count(*) FROM exagent_actor_checkpoints").rows |> hd() |> hd()

  def record(_, _, meta, observer), do: send(observer, {:checkpoint, meta})

  test "old readers can inspect known bytes without writing above their Store level", %{
    descriptor: {_, table} = descriptor
  } do
    store = CheckpointStore.store(descriptor)
    key = {nil, :level}
    assert :ok = store.save.(key, checkpoint(1))
    :ets.insert(table, {:format_level, 2})
    assert {:ok, cp} = store.load.(key)
    assert {:error, {:unsupported_store_format, :store, 2, 1}} = store.save.(key, %{cp | data: 2})
    assert {:ok, ^cp} = store.load.(key)
  end

  @tag :postgres
  test "a schema awaiting v2 cannot read a checkpoint from a later search-path schema", %{
    descriptor: descriptor
  } do
    store = CheckpointStore.store(descriptor)
    key = {nil, :tenant}
    assert :ok = store.save.(key, checkpoint(:private))

    assert {:error, :complete} =
             Repo.transaction(fn ->
               [[previous]] = Repo.query!("SELECT quote_ident(current_schema())").rows
               pending = "pending_#{System.unique_integer([:positive])}"
               Repo.query!("CREATE SCHEMA #{pending}")
               Repo.query!("SET LOCAL search_path TO #{pending}, #{previous}")
               assert {:error, {:unified_migration_required, 2}} = store.load.(key)
               Repo.rollback(:complete)
             end)
  end

  test "an unconfirmed commit keeps its original fence and never reports saved", %{
    descriptor: {_, table}
  } do
    store = CheckpointStore.store({LostAck, table})
    rt = runtime(store, 1)
    handler = make_ref()

    :ok =
      :telemetry.attach(handler, [:exagent, :actor, :checkpoint], &__MODULE__.record/4, self())

    on_exit(fn -> :telemetry.detach(handler) end)
    {:ok, pid} = Actors.get_or_start(rt, :lost_ack, Handler, :first, restart: :transient)
    ref = Process.monitor(pid)
    assert {:error, :unknown} = Actors.hibernate(rt, :lost_ack)
    assert_receive {:checkpoint, %{trigger: :explicit, outcome: :failed}}
    assert {:ok, _} = Actors.call(rt, :lost_ack, :set, :second)
    assert {:error, :conflict} = Actors.hibernate(rt, :lost_ack)
    assert_receive {:DOWN, ^ref, _, ^pid, {:shutdown, :checkpoint_conflict}}
    assert_receive {:checkpoint, %{trigger: :explicit, outcome: :conflict}}
    refute_received {:checkpoint, _}
    assert {:ok, %{data: :first}} = store.load.({nil, :lost_ack})
  end

  test "host JSON round trip and codec mismatch", %{descriptor: descriptor} do
    dump = fn %{data: data, version: 1, calendar: []} -> {:ok, %{"value" => data, "v" => 1}} end
    load = fn %{"value" => data, "v" => 1} -> {:ok, checkpoint(data)} end
    store = CheckpointStore.store(descriptor, codec: {:json, dump, load})
    assert :ok = store.save.({nil, :json}, checkpoint("hola"))
    assert {:ok, %{data: "hola", calendar: [], version: 1}} = store.load.({nil, :json})

    assert {:error, :unsupported_checkpoint_codec} =
             CheckpointStore.store(descriptor).load.({nil, :json})

    assert {:error, :nonportable_checkpoint} = store.save.({nil, :bad_json}, checkpoint(self()))
    assert :not_found = store.load.({nil, :bad_json})
  end

  test "the fence is outside the v1 state budget and oversize restore cannot take the row", %{
    descriptor: descriptor
  } do
    cp = checkpoint("123")
    bytes = :erlang.external_size(cp)
    store = CheckpointStore.store(descriptor)
    assert :ok = store.save.({nil, :bounded}, cp)
    exact = runtime(store, 1, max_state_bytes: bytes)
    small = runtime(store, 2, max_state_bytes: bytes - 1)
    assert {:ok, _} = Actors.get_or_start(exact, :bounded, Handler, nil)

    assert {:error, {:capacity, :state_bytes, ^bytes}} =
             Actors.get_or_start(small, :bounded, Handler, nil)

    assert is_nil(Actors.whereis(small, :bounded))
    assert :ok = Actors.hibernate(exact, :bounded)
  end

  @tag :postgres
  test "migration 2 upgrades v1, protects retained rows, and rolls back only its relation", %{
    descriptor: descriptor
  } do
    assert 2 == ExAgent.Migration.migrated_version(repo: Repo)
    assert :ok = Ecto.Migrator.down(Repo, 2, Migration, log: false)
    assert 1 == ExAgent.Migration.migrated_version(repo: Repo)
    store = CheckpointStore.store(descriptor)
    assert {:error, {:unified_migration_required, 2}} = store.load.({nil, :actor})
    assert :ok = Ecto.Migrator.up(Repo, 2, Migration, log: false)

    assert {:ok, {:error, {:unsupported, :transactional_delivery}}} =
             Repo.transaction(fn -> store.save.({nil, :actor}, checkpoint(0)) end)

    assert :not_found = store.load.({nil, :actor})
    assert :ok = store.save.({nil, :actor}, checkpoint(1))

    assert_raise ArgumentError, ~r/holds data/, fn ->
      Ecto.Migrator.down(Repo, 2, Migration, log: false)
    end

    assert 2 == ExAgent.Migration.migrated_version(repo: Repo)
    assert {:ok, %{data: 1}} = store.load.({nil, :actor})
  end

  defp replace_bytes!({Store.Postgres, repo}, bytes),
    do: repo.query!("UPDATE exagent_actor_checkpoints SET data = $1", [bytes])

  defp replace_bytes!({Store.ETS, table}, bytes) do
    [{key, rev, writer, _}] = :ets.match_object(table, {{:actor_checkpoint, :_}, :_, :_, :_})
    :ets.insert(table, {key, rev, writer, bytes})
  end

  for backend <- [:ets, :postgres] do
    if backend == :postgres, do: @tag(:postgres)

    test "#{backend} refuses ambiguous JSON before committing or calling the host decoder", %{
      descriptor: descriptor
    } do
      test = self()
      dump = fn %{data: data} -> {:ok, %{"value" => data}} end

      load = fn %{"value" => value} ->
        send(test, :decoded)
        {:ok, checkpoint(value)}
      end

      store = CheckpointStore.store(descriptor, codec: {:json, dump, load})
      key = {nil, :ambiguous}
      assert :ok = store.save.(key, checkpoint(1.0))
      assert {:ok, %{data: 1.0} = before} = store.load.(key)
      assert_received :decoded

      for collision <- [
            %{"count" => 1, count: 2},
            %Jason.OrderedObject{values: [{"count", 1}, {"count", 2}]}
          ] do
        assert {:error, :checkpoint_codec_failed} =
                 store.save.(key, %{before | data: [collision]})

        assert {:ok, ^before} = store.load.(key)
        assert_received :decoded
      end

      replace_bytes!(descriptor, <<1, 1>> <> ~S({"value":{"count":1,"\u0063ount":2}}))
      assert {:error, :checkpoint_codec_failed} = store.load.(key)
      refute_received :decoded
    end

    if backend == :postgres, do: @tag(:postgres)

    test "#{backend} refuses unsupported or malformed bytes before registration", %{
      descriptor: descriptor
    } do
      store = CheckpointStore.store(descriptor)
      rt = runtime(store, 1)
      key = {nil, :future}
      assert :ok = store.save.(key, checkpoint(0))
      future = {:unsupported_store_format, :actor_checkpoint, 2, 1}

      for {bytes, expected} <- [
            {<<2, 0>>, future},
            {<<1, 0>> <> :erlang.term_to_binary(%{checkpoint(0) | version: 2}), future},
            {<<1, 99>>, :unsupported_checkpoint_codec},
            {<<1, 0, 0>>, :invalid_checkpoint},
            {<<1, 0>> <>
               :erlang.term_to_binary(%{
                 checkpoint(0)
                 | calendar: List.duplicate({:cron, :daily, "*", "UTC", {:tick, nil}}, 2)
               }), :invalid_checkpoint},
            {<<1, 0>> <> :erlang.term_to_binary(checkpoint(self())), :nonportable_checkpoint}
          ] do
        replace_bytes!(descriptor, bytes)
        assert {:error, ^expected} = Actors.get_or_start(rt, :future, Handler, nil)
        assert is_nil(Actors.whereis(rt, :future))
        assert Actors.count(rt) == 0
      end
    end

    if backend == :postgres, do: @tag(:postgres)

    test "#{backend} rejects volatile values before writing any rows", %{descriptor: descriptor} do
      store = CheckpointStore.store(descriptor)
      port = Port.open({:spawn_executable, System.find_executable("cat")}, [])
      on_exit(fn -> if Port.info(port), do: Port.close(port) end)

      for value <- [self(), & &1, make_ref(), port],
          term <- [%{value => 0}, [1 | value], {1, [value]}] do
        assert {:error, :nonportable_checkpoint} = store.save.({nil, "unsafe"}, checkpoint(term))
      end

      assert count(descriptor) == 0
    end

    if backend == :postgres, do: @tag(:postgres)

    test "#{backend} accepts exactly one CAS in twenty and isolates keys and namespaces", %{
      descriptor: descriptor
    } do
      store = CheckpointStore.store(Store.scoped(descriptor, "alpha"))
      key = {<<255, 0>>, "../" <> <<254>>}
      assert :ok = store.save.(key, checkpoint(:original))
      assert {:ok, cp} = store.load.(key)
      {rev, _token} = cp.store_fence
      assert {:error, :conflict} = store.save.(key, %{cp | store_fence: {rev, <<0::128>>}})

      tasks =
        for i <- 1..20,
            do:
              Task.async(fn ->
                receive do: (:go -> store.save.(key, %{cp | data: i}))
              end)

      Enum.each(tasks, &send(&1.pid, :go))
      assert Enum.frequencies(Task.await_many(tasks)) == %{:ok => 1, {:error, :conflict} => 19}
      assert {:ok, %{data: i}} = store.load.(key)
      assert i in 1..20
      assert :not_found = store.load.({elem(key, 1), elem(key, 0)})
      assert :not_found = CheckpointStore.store(descriptor, namespace: "beta").load.(key)
      assert count(descriptor) == 1
    end

    if backend == :postgres, do: @tag(:postgres)

    test "#{backend} restores cron and re-arms a source via recovered", %{descriptor: descriptor} do
      store = CheckpointStore.store(descriptor)
      rt = runtime(store, 1)
      cp = %{checkpoint(%{feed: true}) | calendar: [{:cron, :daily, "*", "UTC", {:tick, nil}}]}
      assert :ok = store.save.({nil, :root}, cp)

      for _ <- 1..2 do
        assert {:ok, pid} = Actors.get_or_start(rt, :root, Handler, nil)

        assert {:ok,
                %{
                  data: %{restored: true},
                  timers: [:daily],
                  resources: %{{:source, :feed} => %{pid: source}}
                }} = Actors.snapshot(rt, :root)

        assert Process.alive?(source)
        ref = Process.monitor(pid)
        assert {:ok, _} = Actors.call(rt, :root, :pause_feed, nil)
        assert :ok = Actors.hibernate(rt, :root)
        assert_receive {:DOWN, ^ref, _, ^pid, :normal}
      end

      assert {:ok, %{calendar: calendar, data: %{restored: true}}} = store.load.({nil, :root})
      assert calendar == cp.calendar
    end

    if backend == :postgres, do: @tag(:postgres)

    test "#{backend} newer restore fences a transient idle writer at its first attempt", %{
      descriptor: descriptor
    } do
      store = CheckpointStore.store(descriptor)
      assert :ok = store.save.({nil, :shared}, checkpoint(:initial))
      old = runtime(store, 1)
      new = runtime(store, 2)
      handler = make_ref()

      :ok =
        :telemetry.attach(handler, [:exagent, :actor, :checkpoint], &__MODULE__.record/4, self())

      on_exit(fn -> :telemetry.detach(handler) end)

      assert {:ok, stale, client} =
               Actors.get_or_start(old, :shared, Handler, nil,
                 restart: :transient,
                 idle_timeout: 5,
                 attach: self()
               )

      ref = Process.monitor(stale)
      assert {:ok, _} = Actors.call(old, :shared, :set, :stale)
      assert {:ok, _} = Actors.get_or_start(new, :shared, Handler, nil)
      assert :ok = Actors.detach(old, client)
      assert_receive {:checkpoint, %{trigger: :idle, outcome: :conflict}}, 1000
      assert_receive {:DOWN, ^ref, _, ^stale, {:shutdown, :checkpoint_conflict}}
      refute_received {:checkpoint, _}
      assert is_nil(Actors.whereis(old, :shared))
      assert {:ok, %{data: :initial}} = store.load.({nil, :shared})
      assert {:ok, _} = Actors.call(new, :shared, :set, :winner)
      assert :ok = Actors.hibernate(new, :shared)
      assert {:ok, %{data: :winner}} = store.load.({nil, :shared})
    end
  end
end
