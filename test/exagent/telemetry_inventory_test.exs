defmodule ExAgent.TelemetryInventoryTest do
  # W7 criterion 5: every event emitted through the library's emitter is
  # documented in ExAgent.Telemetry, and every event without a metric is a
  # 3.1.0 series listed below. A new event therefore needs both.
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)

  # Published before 3.2.0 without a built-in metric; adding one is a separate
  # decision. Keep this list closed: 3.2.0 events must be in metrics/0.
  @without_metric MapSet.new([
                    [:exagent, :continuation, :recovery],
                    [:exagent, :eval, :online, :delivery],
                    [:exagent, :eval, :online, :discard],
                    [:exagent, :eval, :online, :result],
                    [:exagent, :mcp, :validation_error],
                    [:exagent, :model, :reasoning_prefix, :reset],
                    [:exagent, :run, :start],
                    [:exagent, :store, :postgres, :maintenance_failed],
                    [:exagent, :usage_limits, :budget, :settlement],
                    [:exagent, :usage_limits, :budget, :settlement, :unconfirmed],
                    [:exagent, :usage_limits, :budget, :threshold],
                    [:exagent, :usage_limits, :wrap_up]
                  ])

  # Sites whose event name is computed. Each is covered elsewhere: the actor
  # helper by the event/3 scan, BufferedRequest by the documented embeddings
  # and media paths, and the emitter itself.
  @dynamic_sites MapSet.new([
                   "lib/exagent/coordination/actor.ex",
                   "lib/exagent/run/buffered_request.ex",
                   "lib/exagent/telemetry.ex"
                 ])

  # Raw :telemetry calls belong to the emitter itself, the OpenTelemetry
  # integration, which documents [:exagent, :observability, *] in its own
  # modules, and the MCP catalogue drift event documented in ExAgent.Telemetry.
  @raw_sites MapSet.new([
               "lib/exagent/telemetry.ex",
               "lib/exagent/mcp/client/catalogue.ex",
               "lib/exagent/observability/bounded_processor.ex",
               "lib/exagent/observability/open_telemetry.ex"
             ])

  test "every emitted event is documented and has a metric unless it predates 3.2.0" do
    %{events: events, dynamic: dynamic, raw: raw} = scan()

    assert MapSet.subset?(dynamic, @dynamic_sites),
           "new computed event names in #{inspect(MapSet.difference(dynamic, @dynamic_sites))}"

    assert MapSet.subset?(raw, @raw_sites),
           "raw :telemetry.execute outside the emitter in #{inspect(MapSet.difference(raw, @raw_sites))}"

    documented = documented_events()
    metrics = MapSet.new(ExAgent.Telemetry.metrics(), & &1.event_name)

    undocumented = for {event, file} <- events, event not in documented, do: {event, file}
    assert undocumented == [], "not in ExAgent.Telemetry: #{inspect(undocumented)}"

    missing =
      for {event, file} <- events,
          event not in metrics and event not in @without_metric,
          do: {event, file}

    assert missing == [], "no metric in ExAgent.Telemetry.metrics/0: #{inspect(missing)}"

    stale = for event <- @without_metric, event in metrics, do: event
    assert stale == [], "remove from @without_metric: #{inspect(stale)}"

    emitted = MapSet.new(events, &elem(&1, 0))
    gone = for event <- @without_metric, event not in emitted, do: event
    assert gone == [], "no longer emitted: #{inspect(gone)}"

    for event <- [
          [:exagent, :actor, :topology, :reconcile],
          [:exagent, :actor, :checkpoint],
          [:exagent, :coordination, :journal, :append]
        ],
        do: assert(event in emitted and event in metrics)
  end

  defmodule Member do
    @behaviour ExAgent.Coordination.Actor
    def init(input), do: input
    def handle_signal(_, _, data), do: {data, []}
  end

  def forward(event, measurements, metadata, {pid, root}) do
    if metadata.root_id == root, do: send(pid, {event, measurements, metadata})
  end

  test "topology calls emit one reconcile event with the outcome and step counts" do
    alias ExAgent.Coordination.Actors
    alias ExAgent.Coordination.Actors.Topology

    runtime = %Actors{registry: __MODULE__.Registry, supervisor: __MODULE__.Supervisor}
    start_supervised!({Actors, runtime})
    root = make_ref()
    id = {__MODULE__, root}
    event = [:exagent, :actor, :topology, :reconcile]
    :ok = :telemetry.attach(id, event, &__MODULE__.forward/4, {self(), root})
    on_exit(fn -> :telemetry.detach(id) end)

    one = Topology.new!([[name: :a, callback: Member], [name: :b, callback: Member]], revision: 1)
    two = Topology.new!([[name: :a, callback: Member]], revision: 2)

    assert {:ok, _} = Topology.reconcile(runtime, root, one, expected_revision: nil)
    assert_receive {^event, %{started: 2, stopped: 0, duration: d}, meta}
    assert is_integer(d) and meta.outcome == :converged and meta.mode == :reconcile

    assert {:error, {:conflict, _}} = Topology.reconcile(runtime, root, two, expected_revision: 9)
    assert_receive {^event, %{started: 0, stopped: 0}, %{outcome: :conflict}}

    assert {:ok, _} = Topology.reconcile(runtime, root, two, expected_revision: 1)
    assert_receive {^event, %{started: 0, stopped: 1}, %{outcome: :converged}}

    assert {:error, {:unknown_node, _}} = Topology.ensure_node(runtime, root, two, :zz)
    assert_receive {^event, %{pending: 0}, %{outcome: :error, mode: :ensure}}
    refute_received {^event, _, _}
  end

  defp scan do
    for file <- Path.wildcard(Path.join(@root, "lib/**/*.ex")),
        relative = Path.relative_to(file, @root),
        reduce: %{events: [], dynamic: MapSet.new(), raw: MapSet.new()} do
      acc ->
        {_, acc} =
          file
          |> File.read!()
          |> Code.string_to_quoted!()
          |> Macro.prewalk(acc, &collect(&1, &2, relative))

        acc
    end
    |> Map.update!(:events, &Enum.uniq_by(&1, fn {event, _} -> event end))
  end

  defp collect({{:., _, [{:__aliases__, _, alias}, :execute]}, _, [name | _]} = node, acc, file)
       when alias in [[:ExAgent, :Telemetry], [:Telemetry]] do
    if literal?(name),
      do: {node, %{acc | events: [{[:exagent | name], file} | acc.events]}},
      else: {node, %{acc | dynamic: MapSet.put(acc.dynamic, file)}}
  end

  defp collect({{:., _, [:telemetry, :execute]}, _, _} = node, acc, file),
    do: {node, %{acc | raw: MapSet.put(acc.raw, file)}}

  defp collect({:event, _, [_, name, _]} = node, acc, "lib/exagent/coordination/actor.ex" = file)
       when is_atom(name),
       do: {node, %{acc | events: [{[:exagent, :actor, name], file} | acc.events]}}

  defp collect(node, acc, _file), do: {node, acc}

  defp literal?(name), do: is_list(name) and Enum.all?(name, &is_atom/1)

  # Same reading as mix exagent.api.manifest: a pipe lists alternatives.
  defp documented_events do
    {:docs_v1, _, _, _, %{"en" => docs}, _, _} = Code.fetch_docs(ExAgent.Telemetry)

    for [_, path] <- Regex.scan(~r/`(\[:exagent, [^\]\r\n]+\])`/, docs),
        not String.contains?(path, "*"),
        event <- paths(path),
        into: MapSet.new(),
        do: event
  end

  defp paths(path) do
    path
    |> String.trim_leading("[")
    |> String.trim_trailing("]")
    |> String.split(", ")
    |> Enum.reduce([[]], fn segment, prefixes ->
      for prefix <- prefixes, token <- String.split(segment, " | ") do
        prefix ++ [String.to_atom(String.trim_leading(token, ":"))]
      end
    end)
  end
end
