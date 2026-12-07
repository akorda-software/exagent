defmodule ExAgent.CoordinationRecipesFsmTest do
  # Recipes "Write a state machine as a table" (design §11: no FSM engine) and
  # "Effects as host directives" ({:job}, {:send}, {:publish}). The process
  # test is W7 criterion 4: pure and in process, with checkpoint and :recovered.
  use ExUnit.Case, async: true

  import ExAgent.Coordination.Testing

  alias ExAgent.{Jobs, Store}
  alias ExAgent.Coordination.{Actors, Bus, Signal}
  alias ExAgent.Coordination.Actors.CheckpointStore

  defmodule Order do
    @behaviour ExAgent.Coordination.Actor
    alias ExAgent.Coordination.{Bus, Signal}

    # The whole machine: {phase, event} => next phase. Anything else is refused.
    @transitions %{
      {:pending, :pay} => :paid,
      {:pending, :cancel} => :cancelled,
      {:pending, :expire} => :cancelled,
      {:paid, :ship} => :shipped,
      {:paid, :cancel} => :refunding,
      {:refunding, :refunded} => :cancelled
    }
    @events @transitions |> Map.keys() |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
    @ttl_ms 86_400_000

    def transitions, do: @transitions
    def events, do: @events

    # Portable data only: the bus name, ids and the absolute expiry time.
    def init(%{id: id, customer: customer, bus: bus}) do
      %{
        id: id,
        customer: customer,
        bus: bus,
        phase: :pending,
        expires_at: nil,
        receipt: nil,
        rejected: 0,
        recovered: nil
      }
    end

    def handle_signal(:started, nil, data) do
      data = %{data | expires_at: System.system_time(:millisecond) + @ttl_ms}
      # A calendar entry is checkpointed and restored by the runtime.
      {data, [{:cron, :reminder, "0 9 * * *", "Etc/UTC", {:remind, nil}} | arm(data)]}
    end

    # Recovery re-arms the phase's volatile timers and repeats no effect.
    def handle_signal(:recovered, %{from: from}, data),
      do: {%{data | recovered: from}, arm(data)}

    def handle_signal(:job_finished, %{tag: :receipt, job: job}, data),
      do: {%{data | receipt: job.result}, []}

    def handle_signal(:remind, nil, %{phase: :pending} = data),
      do: {data, [publish(data, "order.reminder")]}

    def handle_signal(:nudge, nil, %{phase: :paid} = data),
      do: {data, [publish(data, "order.nudge")]}

    def handle_signal(event, _payload, data) when event in @events do
      case @transitions[{data.phase, event}] do
        nil -> {%{data | rejected: data.rejected + 1}, []}
        next -> {%{data | phase: next}, enter(next, data)}
      end
    end

    # :published receipts, stale timers and other signals change nothing.
    def handle_signal(_type, _payload, data), do: {data, []}

    # Entry effects run once, on the transition that enters the phase.
    defp enter(:paid, data) do
      [{:cancel_timer, :expire}, {:cancel_timer, :reminder}] ++
        [draft_receipt(data), publish(data, "order.paid")] ++ arm(%{data | phase: :paid})
    end

    defp enter(:shipped, data) do
      [
        {:cancel_timer, :nudge},
        {:send, {:customer, data.customer}, {:order_shipped, data.id}},
        publish(data, "order.shipped")
      ]
    end

    defp enter(phase, data) when phase in [:refunding, :cancelled] do
      [{:cancel_timer, :expire}, {:cancel_timer, :reminder}, {:cancel_timer, :nudge}] ++
        [publish(data, "order.#{phase}")]
    end

    # Interval and one-shot timers are volatile: armed on entry and recovery.
    # The expiry keeps its absolute deadline across a restart.
    defp arm(%{phase: :pending, expires_at: expires_at}) do
      delay = max(expires_at - System.system_time(:millisecond), 0)
      [{:schedule, :expire, delay, {:expire, nil}}]
    end

    defp arm(%{phase: :paid}), do: [{:repeat, :nudge, 3_600_000, {:nudge, nil}}]
    defp arm(_data), do: []

    defp publish(data, type),
      do: {:publish, type, data.bus, Signal.new!(type, %{"order" => data.id})}

    defp draft_receipt(%{id: id, bus: bus}) do
      draft = fn ->
        # The effect worth counting: it must run once per paid order.
        {:ok, _} = Bus.publish(bus, Signal.new!("receipt.drafted", %{"order" => id}))
        {:ok, "receipt-#{id}"}
      end

      {:job, :receipt, "draft receipt", draft, []}
    end
  end

  defmodule Customer do
    @behaviour ExAgent.Coordination.Actor
    def init(_), do: []
    def handle_signal(:order_shipped, id, notices), do: {[id | notices], []}
    def handle_signal(_, _, notices), do: {notices, []}
  end

  @input %{id: 1, customer: 7, bus: :orders_bus}
  @phases [:pending, :paid, :shipped, :refunding, :cancelled]

  describe "pure" do
    test "every row of the table moves the phase and every other event is refused" do
      data = Order.init(@input)

      for phase <- @phases, event <- Order.events() do
        {next, _} = run_handler(Order, %{data | phase: phase}, [{event, nil}])

        case Order.transitions()[{phase, event}] do
          nil -> assert {next.phase, next.rejected} == {phase, 1}
          target -> assert {next.phase, next.rejected} == {target, 0}
        end
      end
    end

    test "entering a phase returns its effects as host directives" do
      {data, [cron, {:schedule, :expire, delay, {:expire, nil}}]} =
        run_handler(Order, Order.init(@input), started: nil)

      assert cron == {:cron, :reminder, "0 9 * * *", "Etc/UTC", {:remind, nil}}
      assert delay in (86_400_000 - 5_000)..86_400_000

      {paid, directives} = run_handler(Order, data, pay: nil)
      assert paid.phase == :paid

      assert [
               {:cancel_timer, :expire},
               {:cancel_timer, :reminder},
               {:job, :receipt, "draft receipt", draft, []},
               {:publish, "order.paid", :orders_bus, %Signal{type: "order.paid"}},
               {:repeat, :nudge, 3_600_000, {:nudge, nil}}
             ] = directives

      assert is_function(draft, 0)

      assert {%{phase: :shipped}, shipped} = run_handler(Order, paid, ship: nil)
      assert {:send, {:customer, 7}, {:order_shipped, 1}} in shipped
      assert Enum.any?(shipped, &match?({:publish, _, _, %Signal{type: "order.shipped"}}, &1))
    end

    test "recovery re-arms volatile timers, keeps the deadline and repeats no effect" do
      data = Order.init(@input)

      for phase <- @phases do
        {recovered, directives} =
          run_handler(Order, %{data | phase: phase, expires_at: 0}, recovered: %{from: :input})

        assert recovered.recovered == :input
        assert Enum.all?(directives, &(elem(&1, 0) in [:schedule, :repeat]))
      end

      # An expiry already past fires at once after recovery.
      assert {_, [{:schedule, :expire, 0, {:expire, nil}}]} =
               run_handler(Order, %{data | expires_at: 0}, recovered: %{from: :checkpoint})
    end
  end

  describe "in process" do
    @describetag :capture_log
    setup do
      unique = System.unique_integer([:positive])
      name = fn suffix -> :"#{__MODULE__}.#{suffix}.#{unique}" end
      table = name.(:table)
      start_supervised!({Store.ETS, name: table})
      bus = name.(:bus)
      start_supervised!({Bus, name: bus})
      jobs = start_supervised!({Jobs, name: name.(:jobs), max_running: 4})

      runtime = %Actors{
        registry: name.(:registry),
        supervisor: name.(:actors),
        jobs: jobs,
        checkpoint_store: CheckpointStore.store({Store.ETS, table}),
        # A fixed delay stands in for Actors.Calendar.scheduler/1 (crontab).
        next_fire: fn _expression, _zone -> {:ok, 60_000} end
      }

      start_supervised!({Actors, runtime})
      {:ok, _} = Bus.subscribe(bus, "order.**", pid: self())
      {:ok, _} = Bus.subscribe(bus, "receipt.**", pid: self())
      %{runtime: runtime, input: %{@input | bus: bus}}
    end

    test "checkpoint, :recovered and a kill never replay an entry effect", %{
      runtime: runtime,
      input: input
    } do
      order = {:order, 1}
      {:ok, _} = Actors.start(runtime, {:customer, 7}, Customer, nil)
      {:ok, _} = Actors.get_or_start(runtime, order, Order, input, restart: :transient)
      assert timers(runtime, order) == [:expire, :reminder]

      # Hibernate in :pending. The cron entry travels in the checkpoint; the
      # one-shot expiry is re-armed by :recovered with the same deadline.
      assert :ok = Actors.hibernate(runtime, order)
      assert Actors.whereis(runtime, order) == nil

      assert {:ok, %{data: %{phase: :pending}, calendar: [{:cron, :reminder, _, _, _}]}} =
               runtime.checkpoint_store.load.({nil, order})

      {:ok, _} = Actors.get_or_start(runtime, order, Order, input, restart: :transient)
      assert {:ok, %{recovered: :checkpoint, phase: :pending}} = peek(runtime, order)
      assert timers(runtime, order) == [:expire, :reminder]

      # :pay runs each entry effect once.
      assert {:ok, %{phase: :paid}} = Actors.call(runtime, order, :pay, nil)
      assert_signal("order.paid", 5_000)
      assert_signal("receipt.drafted", 5_000)
      wait_until(fn -> match?({:ok, %{receipt: "receipt-1"}}, peek(runtime, order)) end)
      assert timers(runtime, order) == [:nudge]

      assert :ok = Actors.hibernate(runtime, order)
      {:ok, pid} = Actors.get_or_start(runtime, order, Order, input, restart: :transient)
      assert timers(runtime, order) == [:nudge]

      # A kill restarts the transient root from its last checkpoint.
      Process.exit(pid, :kill)
      wait_until(fn -> Actors.whereis(runtime, order) not in [nil, pid] end)

      assert {:ok, %{phase: :paid, receipt: "receipt-1", recovered: :checkpoint}} =
               peek(runtime, order)

      assert timers(runtime, order) == [:nudge]
      refute_receive {:signal, %Signal{}}, 100

      assert {:ok, %{phase: :shipped}} = Actors.call(runtime, order, :ship, nil)
      assert_signal("order.shipped", 5_000)
      wait_until(fn -> Actors.call(runtime, {:customer, 7}, :peek, nil) == {:ok, [1]} end)
      assert timers(runtime, order) == []
      assert {:ok, %{phase: :shipped, rejected: 1}} = Actors.call(runtime, order, :pay, nil)
    end
  end

  defp peek(runtime, order), do: Actors.call(runtime, order, :peek, nil)

  defp timers(runtime, order) do
    {:ok, %{timers: timers}} = Actors.snapshot(runtime, order)
    Enum.sort(timers)
  end

  defp wait_until(fun, tries \\ 400) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("condition not reached")

      true ->
        Process.sleep(5)
        wait_until(fun, tries - 1)
    end
  end
end
