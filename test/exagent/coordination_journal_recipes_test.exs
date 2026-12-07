defmodule ExAgent.Coordination.JournalRecipesTest do
  use ExUnit.Case, async: false
  alias ExAgent.{Store, TestRepo}
  alias ExAgent.Coordination.{Actors, Bus, Journal, Signal}
  alias ExAgent.Coordination.Actors.CheckpointStore
  alias ExAgent.Test.DocumentationSnippet

  @guide "docs/guides/signals.md"
  @consumer "### Read recent signals and resume a consumer"
  @outbox "### Commit an outbox with the domain write"

  defmodule Repo do
    use Ecto.Repo, otp_app: :exagent, adapter: Ecto.Adapters.Postgres
  end

  defmodule Migration do
    use Ecto.Migration

    def up do
      ExAgent.Migration.up(version: 2)
      Oban.Migration.up(prefix: prefix())
    end
  end

  defmodule Subscriber do
    @behaviour ExAgent.Coordination.Actor
    def init(data), do: data

    def handle_signal(type, _, data) when type in [:started, :recovered] do
      run = Agent.get(ExAgent.Coordination.JournalRecipesTest.Host, & &1)
      task = %{id: :reader, start: {Task, :start_link, [fn -> run.(type, data.cursor) end]}}
      {data, [{:spawn_process, :reader, task}]}
    end

    def handle_signal(_, _, data), do: {data, []}
  end

  defp block(heading, ordinal \\ 1, lang \\ "elixir"),
    do: DocumentationSnippet.block(@guide, heading, ordinal, lang)

  setup_all do
    for heading <- [@consumer, @outbox], do: DocumentationSnippet.eval(block(heading))
    :ok
  end

  setup context do
    if context[:postgres] do
      schema = "journal_#{System.unique_integer([:positive])}"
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

      start_supervised!({Repo, opts ++ [parameters: [search_path: schema], log: false]})
      :ok = Ecto.Migrator.up(Repo, 2, Migration, prefix: schema, log: false)
      %{descriptor: {Store.Postgres, Repo}, schema: schema}
    else
      start_supervised!({Store.ETS, name: __MODULE__.Store})
      %{descriptor: {Store.ETS, __MODULE__.Store}}
    end
  end

  test "a killed consumer restores 30 and merges concurrent replay and live orders", ctx do
    recover(ctx.descriptor)
  end

  @tag :postgres
  test "the actor restores its committed projection from PostgreSQL after kill at 30", ctx do
    recover(ctx.descriptor)
  end

  defp recover(descriptor) do
    owner = self()
    store = CheckpointStore.store(descriptor, namespace: "journal")

    rt = %Actors{
      registry: __MODULE__.Registry,
      supervisor: __MODULE__.Actors,
      checkpoint_store: store
    }

    key = {rt.partition, :orders}
    bus = start_supervised!({Bus, name: __MODULE__.Bus})
    j = start_supervised!({Journal, bus: bus, max_message_queue_len: 256})
    start_supervised!({Actors, rt})
    initial = %{version: 1, data: %{cursor: :origin, ids: []}, calendar: []}

    run = fn type, cursor ->
      send(owner, {type, cursor})

      commit = fn expected, entries, last ->
        checkpoint =
          case store.load.(key) do
            {:ok, cp} -> cp
            :not_found -> initial
          end

        assert checkpoint.data.cursor == expected
        ids = checkpoint.data.ids ++ Enum.map(entries, fn {_, s} -> s.id end)
        :ok = store.save.(key, %{checkpoint | data: %{cursor: last, ids: ids}})
        send(owner, {:committed, length(ids), last, self()})
        if length(ids) in [30, 78] and entries != [], do: receive(do: (:continue -> :ok))
        :ok
      end

      apply(MyApp.JournalConsumer, :run, [j, "orders.*", cursor, commit])
    end

    start_supervised!(%{
      id: :host,
      start: {Agent, :start_link, [fn -> run end, [name: __MODULE__.Host]]}
    })

    {:ok, pid} = Actors.get_or_start(rt, :orders, Subscriber, initial.data)
    assert_receive {:started, :origin}
    burst(bus, 1..30)
    assert_receive {:committed, 30, pos, reader}, 2_000
    killed = Process.monitor(reader)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^killed, :process, ^reader, _}, 2_000
    burst(bus, 31..90)
    {:ok, replacement} = Actors.get_or_start(rt, :orders, Subscriber, initial.data)
    refute replacement == pid
    assert_receive {:recovered, ^pos}, 2_000
    # The final short replay page has already been read, but its transaction
    # has not returned to the watch loop. Live arrivals must wake that loop.
    assert_receive {:committed, 78, _, resumed}, 2_000
    burst(bus, 91..120)
    send(resumed, :continue)
    {:ok, page, last} = Journal.events_since(j, :origin, "orders.*", 120)
    expected = Enum.map(page, fn {_, s} -> s.id end)
    assert length(expected) == 102
    assert length(Enum.uniq(expected)) == 102
    assert_receive {:committed, 102, ^last, ^resumed}, 2_000
    assert {:ok, %{data: %{cursor: ^last, ids: ^expected}}} = store.load.(key)
  end

  defp burst(bus, range) do
    time = ~U[2026-01-01 00:00:00.000Z]

    range
    |> Enum.chunk_every(ceil(Range.size(range) / 3))
    |> Task.async_stream(fn numbers ->
      batch =
        for n <- numbers do
          type = if n > 30 and rem(n, 5) == 0, do: "secrets.other", else: "orders.paid"
          Signal.new!(type, n, id: Integer.to_string(n), time: time)
        end

      {:ok, %{deliveries: rows}} = Bus.publish(bus, batch)
      assert Enum.all?(rows, &(&1.status == :accepted))
    end)
    |> Enum.each(fn {:ok, true} -> :ok end)
  end

  test "the documented policy and await check select the intended request" do
    {spec, _} = DocumentationSnippet.eval(block("### Apply a policy before publication"))
    bus = start_supervised!(spec)
    {:ok, _} = Bus.subscribe(bus, "**", pid: self(), where: & &1.metadata["checked"])
    assert {:error, {:rejected, :tenant_required}} = Bus.publish(bus, Signal.new!("order.done"))
    signal = Signal.new!("order.done", %{}, subject: "tenant", correlation_id: "one")
    {:ok, _} = Bus.publish(bus, signal)
    assert_receive {:signal, %{metadata: %{"checked" => true}} = checked}

    assert {{:ok, ^checked}, _} =
             DocumentationSnippet.eval(block("### Wait for a milestone"),
               bus: bus,
               request_id: "one",
               lookup_completed: fn "one" -> {:ok, checked} end
             )
  end

  @tag :postgres
  test "domain write, event and Oban job survive a writer crash before publish once", %{
    schema: schema
  } do
    Repo.query!(block(@outbox, 1, "sql").code)
    Repo.query!("CREATE TABLE orders (id text PRIMARY KEY)")
    oban = __MODULE__.Oban

    start_supervised!(
      {Oban,
       name: oban, repo: Repo, prefix: schema, testing: :manual, notifier: Oban.Notifiers.Isolated}
    )

    bus = start_supervised!({Bus, name: MyApp.Bus})
    {:ok, _} = Bus.subscribe(bus, "**", pid: self())
    signal = Signal.new!("order.paid", %{"paid" => true}, source: "/orders", id: "ce-order-17")

    domain = fn repo ->
      repo.query!("INSERT INTO orders VALUES ($1)", ["17"])
      :ok
    end

    owner = self()

    {writer, ref} =
      spawn_monitor(fn ->
        result = apply(MyApp.PublishOutbox, :enqueue, [oban, signal, domain])
        send(owner, {:commit, result})
        Process.sleep(:infinity)
      end)

    assert_receive {:commit, {:ok, "ce-order-17"}}, 2_000
    Process.exit(writer, :kill)
    assert_receive {:DOWN, ^ref, :process, ^writer, :killed}
    refute_received {:signal, _}
    assert Repo.query!("SELECT id FROM orders").rows == [["17"]]

    assert Repo.query!("SELECT event->>'id', state FROM signal_outbox").rows == [
             [signal.id, "pending"]
           ]

    assert %{success: 1} = Oban.drain_queue(oban, queue: :signals)
    assert_receive {:signal, ^signal}
    assert Repo.query!("SELECT state FROM signal_outbox").rows == [["sent"]]
    assert %{success: 0} = Oban.drain_queue(oban, queue: :signals)

    assert :ok =
             apply(MyApp.PublishOutbox, :perform, [
               %Oban.Job{conf: Oban.config(oban), args: %{"id" => signal.id}}
             ])

    refute_received {:signal, _}
    # A conflict after a second domain insert must roll that domain insert back.
    another = fn repo ->
      repo.query!("INSERT INTO orders VALUES ('18')")
      :ok
    end

    assert_raise Postgrex.Error, fn ->
      apply(MyApp.PublishOutbox, :enqueue, [oban, signal, another])
    end

    assert Repo.query!("SELECT id FROM orders").rows == [["17"]]
  end
end
