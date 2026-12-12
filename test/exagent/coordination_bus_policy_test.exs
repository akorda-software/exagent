defmodule ExAgent.Coordination.BusPolicyTest do
  use ExUnit.Case, async: true
  alias ExAgent.Coordination.{Actors, Bus, Signal}

  defmodule Sender do
    @behaviour ExAgent.Coordination.Actor
    def init(owner), do: owner
    def handle_signal(:emit, {bus, s}, owner), do: {owner, [{:publish, :batch, bus, s}]}

    def handle_signal(type, result, owner) do
      send(owner, {type, result})
      {owner, []}
    end
  end

  def admit(%Signal{subject: nil}, _), do: {:error, :tenant_required}

  def admit(s, owner) do
    send(owner, {:admitting, self()})
    {:ok, %{s | type: "orders.admitted"}}
  end

  def delivered(_, _, %{subscription_id: id}, {id, owner}), do: send(owner, {:sender, self()})
  def delivered([_, _, _, :publish], _, %{outcome: o}, {_, owner}), do: send(owner, {:outcome, o})
  def delivered(_, _, _, _), do: :ok

  test "both publication paths reject a whole batch and enrich before route selection and where" do
    bus =
      start_supervised!(
        {Bus, name: __MODULE__.Bus, before_publish: {__MODULE__, :admit, [self()]}}
      )

    rt = %Actors{registry: __MODULE__.Registry, supervisor: __MODULE__.Actors}
    start_supervised!({Actors, rt})
    {:ok, _} = Actors.start(rt, :publisher, Sender, self())

    {:ok, subscription} =
      Bus.subscribe(bus, "orders.admitted", pid: self(), where: &(&1.subject == "tenant"))

    handler = make_ref()

    :telemetry.attach_many(
      handler,
      [[:exagent, :coordination, :bus, :delivery], [:exagent, :coordination, :bus, :publish]],
      &__MODULE__.delivered/4,
      {subscription, self()}
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    good = Signal.new!("raw.input", "private", subject: "tenant")
    bad = Signal.new!("raw.input", "private")
    changed = %{good | type: "orders.admitted"}
    assert {:error, {:rejected, :tenant_required}} = Bus.publish(bus, [good, bad])
    assert_received {:admitting, _}
    assert_received {:outcome, :rejected}
    assert {:ok, %{deliveries: [%{status: :accepted}]}} = Bus.publish(bus, good)
    assert_received {:outcome, :published}
    # The hook runs in an interruptible process; the caller performs the send.
    assert_received {:admitting, admitter}
    assert_received {:sender, sender}
    assert sender == self()
    refute admitter in [self(), bus]
    assert_receive {:signal, ^changed}
    assert {:ok, _} = Actors.call(rt, :publisher, :emit, {bus, [good, bad]})

    assert_receive {:directive_failed,
                    %{target: {:publish, :batch}, reason: {:rejected, :tenant_required}}}

    assert {:ok, _} = Actors.call(rt, :publisher, :emit, {bus, good})
    assert_receive {:published, %{tag: :batch, deliveries: [%{status: :accepted}]}}
    assert_receive {:signal, ^changed}
    refute_received {:signal, _}
  end

  test "policy exceptions and invalid returns are typed and redact the envelope; blocking uses the common deadline" do
    owner = self()

    hook = fn s ->
      case s.type do
        "throw" ->
          throw(s)

        "raise" ->
          raise inspect(s)

        "exit" ->
          exit(s)

        "invalid" ->
          %{s | id: nil}

        "invalid.trace" ->
          %{s | metadata: %{traceparent: ""}}

        "hold" ->
          send(owner, {:waiting, self()})
          Process.sleep(:infinity)

        "die" ->
          Process.exit(self(), :kill)

        "ok" ->
          s
      end
    end

    bus = start_supervised!({Bus, name: __MODULE__.Bus, before_publish: hook})
    {:ok, _} = Bus.subscribe(bus, "**", pid: self())

    for {type, reason} <- [
          {"throw", :hook_failed},
          {"exit", :hook_failed},
          {"raise", :hook_failed},
          {"die", :hook_failed},
          {"invalid", :invalid_hook_result},
          {"invalid.trace", :invalid_hook_result}
        ] do
      assert {:error, {:rejected, ^reason}} = Bus.publish(bus, Signal.new!(type, "sensitive"))
    end

    start = System.monotonic_time(:millisecond)

    assert {:error, {:rejected, :timeout}} =
             Bus.publish(bus, [Signal.new!("ok"), Signal.new!("hold")], timeout: 100)

    assert System.monotonic_time(:millisecond) - start < 900
    assert_received {:waiting, pid}
    refute Process.alive?(pid)
    refute_received {:signal, _}
  end

  test "await subscribes before the state check and never consumes a previous winner" do
    bus = start_supervised!({Bus, name: __MODULE__.Bus})
    s = Signal.new!("orders.paid")

    for _ <- 1..20 do
      send(self(), {:signal, s})

      check = fn ->
        Bus.publish(bus, s)
        :pending
      end

      assert {:ok, ^s} = Bus.await(bus, "orders.*", check: check)
      assert {:error, :timeout} = Bus.await(bus, "orders.*", timeout: 2)
      assert_received {:signal, ^s}
    end

    assert {:ok, ^s} = Bus.await(bus, "orders.*", check: fn -> {:ok, s} end)

    # Waiter death releases the subscription asynchronously through the Bus
    # monitor, so a finished waiter may still be listed as `:not_running`;
    # no live waiter may remain to consume the publication.
    assert {:ok, %{deliveries: deliveries}} = Bus.publish(bus, s)
    assert Enum.all?(deliveries, &(&1.status == :not_running))
    refute_received {:signal, _}
  end

  test "await death or a timeout during registration/check leaves no live waiter" do
    bus = start_supervised!({Bus, name: __MODULE__.Bus})
    owner = self()

    block = fn ->
      send(owner, {:check, self()})
      Process.sleep(:infinity)
    end

    caller = spawn(fn -> Bus.await(bus, "**", check: block) end)
    assert_receive {:check, waiter}
    ref = Process.monitor(waiter)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    :sys.suspend(bus)

    try do
      assert {:error, :timeout} = Bus.await(bus, "**", timeout: 10)
    after
      :sys.resume(bus)
    end

    assert {:error, :timeout} = Bus.await(bus, "**", check: block, timeout: 50)
    assert_received {:check, waiter2}
    refute Process.alive?(waiter2)
  end

  test "a live await predicate failure is distinct from a timeout and preserves other deliveries" do
    bus = start_supervised!({Bus, name: __MODULE__.Bus})
    {:ok, _} = Bus.subscribe(bus, "order.*", pid: self())
    signal = Signal.new!("order.done")
    owner = self()

    check = fn ->
      send(owner, :waiting)
      :pending
    end

    waiter =
      Task.async(fn ->
        Bus.await(bus, "order.*", check: check, where: fn _ -> raise "private" end, timeout: 500)
      end)

    assert_receive :waiting, 1_000
    assert {:ok, %{deliveries: [%{status: :accepted}]}} = Bus.publish(bus, signal)
    assert_received {:signal, ^signal}
    assert {:error, :check_failed} = Task.await(waiter)
  end

  test "await observes a Bus that terminates after registration" do
    bus = start_supervised!({Bus, name: __MODULE__.Bus}, restart: :temporary)
    owner = self()

    check = fn ->
      send(owner, :registered)
      :pending
    end

    waiter = Task.async(fn -> Bus.await(bus, "**", check: check, timeout: 5_000) end)
    assert_receive :registered, 1_000
    GenServer.stop(bus)
    assert {:error, :not_running} = Task.await(waiter)
  end

  test "host checks cannot impersonate registration failures" do
    bus = start_supervised!({Bus, name: __MODULE__.Bus})
    signal = Signal.new!("order.done")

    assert {:error, :invalid_check_result} = Bus.await(bus, "**", check: fn -> {:ok, :done} end)

    for reason <- [:timeout, :noproc] do
      assert {:error, :check_failed} =
               Bus.await(bus, "**", check: fn -> exit({reason, :host}) end)

      assert {:error, :check_failed} =
               Bus.await(bus, "**",
                 check: fn -> {:ok, signal} end,
                 where: fn _ -> exit({reason, :host}) end
               )
    end
  end
end
