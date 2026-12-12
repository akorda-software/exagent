defmodule ExAgent.ToolDataTest do
  # K4/K5 cut 11: tools stream application data with RunContext.emit/4, and
  # child_events: :all hands a run's sink to the children of run_child/4.
  use ExUnit.Case, async: true

  alias ExAgent.{Event, PubSub, RunContext, Server, Tool}
  alias ExAgent.Message.{Part, Request}
  alias ExAgent.Models.Test

  defp call(name, id \\ "c1"),
    do: {:tool_calls, [%Part.ToolCall{tool_name: name, tool_call_id: id, args: %{}}]}

  defp tool(name, fun) do
    Tool.new(
      name: name,
      parameters_json_schema: %{"type" => "object", "properties" => %{}},
      call: fn ctx, _args -> fun.(ctx) end
    )
  end

  defp agent(name, fun, final \\ "done"),
    do: ExAgent.new(model: %Test{script: [call(name), final]}, tools: [tool(name, fun)])

  defp elements(agent, opts \\ []), do: agent |> ExAgent.run_stream("go", opts) |> Enum.to_list()

  describe "RunContext.emit/4" do
    test "a queued event from another emitter cannot overwrite a completed run" do
      owner = self()

      progress = fn ctx ->
        emitter =
          spawn(fn ->
            receive do
              :emit -> RunContext.emit(ctx, "late", %{})
            after
              5_000 -> :ok
            end
          end)

        send(owner, {:emitter, emitter})
        "ok"
      end

      stream = ExAgent.run_stream(agent("progress", progress), "go")

      assert {:suspended, :end_of_steps, next} =
               Enumerable.reduce(stream, {:cont, nil}, fn
                 {:run_step_finished, %{step: 2}}, _ -> {:suspend, :end_of_steps}
                 {:tool_data, %{name: "late"}}, _ -> {:suspend, :data}
                 event, _ -> {:cont, event}
               end)

      # Hold demand, queue the concurrent emission, then let the run finish
      # while the last element still awaits the consumer's acknowledgment.
      assert_received {:emitter, emitter}
      1 = :erlang.trace(emitter, true, [:send])
      send(emitter, :emit)
      assert_receive {:trace, ^emitter, :send, {_, :emit, ^emitter, _, _}, guardian}, 1_000
      1 = :erlang.trace(guardian, true, [:receive])
      assert {:suspended, :data, next} = next.({:cont, nil})
      assert_receive {:trace, ^guardian, :receive, {_, :terminal, _}}, 1_000
      assert_receive {:trace, ^guardian, :receive, {:DOWN, _, :process, _, :normal}}, 1_000

      assert {status, {:result, %{output: "done"}}} = next.({:cont, nil})
      assert status in [:halted, :done]
    end

    test "event labels, nested keys and values release the source buffer" do
      progress = fn ctx ->
        slice = binary_part(:binary.copy("a", 2_200_000), 60, 110)
        :ok = RunContext.emit(ctx, slice, %{slice => [slice]}, id: slice)
        "done"
      end

      stream = elements(agent("progress", progress))

      assert {:tool_data, %{name: name, part_id: id, data: data}} =
               List.keyfind(stream, :tool_data, 0)

      assert [{key, [item]}] = Map.to_list(data)

      for value <- [name, id, key, item] do
        assert value == String.duplicate("a", 110)
        assert :binary.referenced_byte_size(value) == byte_size(value)
      end
    end

    test "emissions keep their order and part id; the 257th is refused without changing the outcome" do
      owner = self()

      progress = fn ctx ->
        :ok = RunContext.emit(ctx, "progress", %{done: 1}, id: "p1")
        :ok = RunContext.emit(ctx, "progress", %{done: 2}, id: "p1", transient: true)
        results = for n <- 3..257, do: RunContext.emit(ctx, "row", %{"canary_n" => n})
        send(owner, {:results, results})
        "finished"
      end

      stream = elements(agent("progress", progress))

      assert {:tool_call_started, %{call_ref: reference}} =
               List.keyfind(stream, :tool_call_started, 0)

      data = for {:tool_data, data} <- stream, do: data

      assert [
               %{part_id: "p1", name: "progress", data: %{"done" => 1}, transient: false},
               %{part_id: "p1", name: "progress", data: %{"done" => 2}, transient: true}
               | rows
             ] = data

      assert length(rows) == 254
      assert Enum.all?(data, &match?(%{step: 1, call_ref: ^reference, tool: "progress"}, &1))
      assert rows |> Enum.map(& &1.part_id) |> Enum.uniq() |> length() == 254

      assert_received {:results, results}
      assert Enum.take(results, -1) == [{:error, :tool_data_limit}]
      assert Enum.count(results, &(&1 == :ok)) == 254

      # The call's outcome and the history are unchanged by the data.
      {:result, result} = List.last(stream)

      assert [%Part.ToolReturn{status: :succeeded, content: "finished"}] =
               for(
                 %Request{parts: parts} <- result.messages,
                 %Part.ToolReturn{} = p <- parts,
                 do: p
               )

      refute inspect(result.messages) =~ "canary_n"
    end

    test "rejects invalid data and calls outside a tool, with or without a stream" do
      owner = self()

      probe = fn ctx ->
        send(owner, {
          :emits,
          [
            RunContext.emit(ctx, "", %{}),
            RunContext.emit(ctx, "x", %{"bad" => {:tuple}}),
            RunContext.emit(ctx, "x", [1]),
            RunContext.emit(ctx, "x", %{"big" => String.duplicate("a", 65_536)}),
            RunContext.emit(ctx, "x", %{}, id: ""),
            RunContext.emit(ctx, "x", %{}, unknown: true),
            RunContext.emit(ctx, "x", %{a: 1})
          ]
        })

        "ok"
      end

      expected = List.duplicate({:error, :invalid_tool_data}, 6) ++ [:ok]

      # Without a stream a valid emission is :ok and invalid ones still fail.
      assert {:ok, _} = ExAgent.run(agent("probe", probe), "go")
      assert_received {:emits, ^expected}

      assert [_ | _] = elements(agent("probe", probe))
      assert_received {:emits, ^expected}

      instructions = fn ctx ->
        send(owner, {:outside, RunContext.emit(ctx, "x", %{})})
        "Be brief."
      end

      agent = ExAgent.new(model: %Test{script: ["hi"]}, instructions: [instructions])
      assert {:ok, _} = ExAgent.run(agent, "go")
      assert_received {:outside, {:error, :not_in_tool_call}}
    end
  end

  describe "child_events" do
    defp delegating(child, grandchild \\ nil) do
      leaf = ExAgent.new(model: %Test{script: ["leaf answer"]})

      middle =
        if grandchild,
          do: agent("sub", fn ctx -> elem(ExAgent.run_child(ctx, leaf, "deeper"), 1).output end),
          else: child

      agent("delegate", fn ctx ->
        {:ok, result} = ExAgent.run_child(ctx, middle, "sub task")
        result.output
      end)
    end

    test ":all streams the child's elements with its lineage; :none does not" do
      parent = delegating(ExAgent.new(model: %Test{script: ["child answer"]}))
      stream = elements(parent, child_events: :all)
      {:result, result} = List.last(stream)
      children = for {:child, lineage, element} <- stream, do: {lineage, element}

      assert [{lineage, {:run_started, _}} | _] = children
      assert lineage.parent_run_id == result.run_id
      assert lineage.root_run_id == result.run_id
      refute lineage.run_id == result.run_id
      assert Enum.all?(children, fn {l, _} -> l == lineage end)

      types = Enum.map(children, fn {_, {type, _}} -> type end)
      assert :model_response in types and :text_delta in types
      assert List.last(types) == :run_step_finished

      assert [] == for({:child, _, _} <- elements(parent), do: :child)
    end

    test "a grandchild arrives once, with its own parent and the root" do
      stream = elements(delegating(nil, :grandchild), child_events: :all)
      {:result, result} = List.last(stream)

      lineages =
        stream
        |> Enum.flat_map(fn
          {:child, lineage, {_type, _data}} -> [lineage]
          _ -> []
        end)
        |> Enum.uniq()

      assert [child, grandchild] = lineages
      assert child.parent_run_id == result.run_id
      assert grandchild.parent_run_id == child.run_id
      assert grandchild.root_run_id == result.run_id
    end

    test "a Server publishes child events and buffers only non-transient data" do
      data = fn ctx ->
        :ok = RunContext.emit(ctx, "kept", %{"n" => 1})
        :ok = RunContext.emit(ctx, "live", %{"n" => 2}, transient: true)
        "sent"
      end

      child = agent("data", data, "child done")

      server =
        start_supervised!({Server, agent: delegating(child), pubsub: :local}, id: make_ref())

      {:ok, health} = Server.health(server)

      :ok =
        PubSub.subscribe(
          {ExAgent.PubSub.Local, []},
          Event.agent_topic(health.agent_id, health.namespace)
        )

      assert {:ok, %{run_id: root}} = Server.chat(server, "go", child_events: :all)
      live = receive_events([])
      assert {:ok, %{items: buffered, cursor: _}} = Server.events_since(server, nil)

      names = fn events -> for %Event{type: :tool_data, payload: p} <- events, do: p.name end
      assert names.(live) == ["kept", "live"]
      assert names.(buffered) == ["kept"]

      [kept | _] = for %Event{type: :tool_data} = e <- live, do: e
      assert kept.root_run_id == root and kept.parent_run_id == root
      refute kept.run_id == root
      assert Enum.any?(live, &(&1.type == :run_started and &1.run_id == kept.run_id))
    end
  end

  defp receive_events(acc) do
    receive do
      {:exagent_event, %Event{type: :run_finished} = event} -> Enum.reverse([event | acc])
      {:exagent_event, event} -> receive_events([event | acc])
    after
      2_000 -> flunk("no terminal event")
    end
  end
end
