defmodule ExAgent.SteeringTest do
  use ExUnit.Case, async: true
  alias ExAgent.{Compaction, Event, Guardrail, Message, Plan, RunError, Server, Steering, Tool}
  alias ExAgent.Message.Part
  alias ExAgent.Models.Test

  defp gate(owner, label, value) do
    send(owner, {label, self()})

    receive do
      :release -> value
    end
  end

  defp opts(owner), do: [on_steering: fn handle -> send(owner, {:handle, handle}) end]
  defp users(messages), do: for(%Part.User{content: text} <- Message.parts(messages), do: text)
  defp model(script), do: %Test{script: script}

  defp collect(handle, fun, count) do
    task = Task.async(fun)
    await_pending(handle.pid, count, System.monotonic_time(:millisecond) + 5000)
    task
  end

  # Wait for admission, independent of scheduler ordering between callers.
  defp await_pending(pid, count, deadline) do
    unless length(:sys.get_state(pid).pending) == count do
      assert System.monotonic_time(:millisecond) < deadline, "missing correction"
      Process.sleep(1)
      await_pending(pid, count, deadline)
    end
  end

  defp enqueue(handle, text, count),
    do: collect(handle, fn -> Steering.correct(handle, text) end, count)

  test "Server applies FIFO user parts after tool results and publishes correlated Event v2 receipts" do
    owner = self()

    tool =
      Tool.new(
        name: "read",
        takes_ctx: false,
        parameters_json_schema: %{"type" => "object"},
        call: fn _ -> gate(owner, :tool, "observed") end
      )

    script = [
      {:tool_calls, [%Part.ToolCall{tool_name: "read", tool_call_id: "c", args: %{}}]},
      fn messages, _ ->
        send(owner, {:sent, messages})
        "done"
      end
    ]

    server = start_supervised!({Server, agent: ExAgent.new(model: model(script), tools: [tool])})
    turn = Task.async(fn -> Server.chat(server, "begin") end)
    assert_receive {:tool, worker}, 5000

    {:ok, %{items: [%Event{type: :run_started, run_id: id} | _], cursor: _}} =
      Server.events_since(server, nil)

    handle = :sys.get_state(server).current.steering
    a = collect(handle, fn -> Server.steer_run(server, id, "first") end, 1)
    b = collect(handle, fn -> Server.steer_run(server, id, "second") end, 2)
    assert {:error, :run_not_active} = Server.steer_run(server, "stale", "late")
    assert {:ok, %{pending: 0}} = Server.health(server)
    send(worker, :release)

    assert {:ok, a} = Task.await(a)
    assert {:ok, b} = Task.await(b)
    assert a.step == 2 and b.step == 2 and a.correction_id != b.correction_id
    assert {:ok, result} = Task.await(turn)
    assert_receive {:sent, messages}

    assert [
             %Part.User{},
             %Part.ToolCall{tool_call_id: "c"},
             %Part.ToolReturn{tool_call_id: "c"},
             %Part.User{content: "first"},
             %Part.User{content: "second"}
           ] = Message.parts(messages)

    assert Enum.drop(result.messages, -1) == messages
    assert Server.history(server) == {:ok, result.new_messages}
    assert {:error, :run_not_active} = Server.steer_run(server, id, "late")
    {:ok, %{items: events, cursor: _}} = Server.events_since(server, nil)
    corrected = Enum.filter(events, &(&1.type == :steering_applied))
    assert Enum.map(corrected, & &1.payload) == [a, b]
    assert Enum.all?(corrected, &(&1.version == 2 and &1.run_id == id and &1.source == :run))
    assert Enum.map(corrected, &Event.strip_content/1) == corrected
    [first, second] = corrected
    assert Enum.find(events, &(&1.type == :tool_call_finished)).seq < first.seq

    assert second.seq <
             Enum.find(events, &(&1.type == :model_response and &1.payload.step == 2)).seq
  end

  test "a correction during the terminal request finishes inactive and never becomes another turn" do
    owner = self()

    agent =
      ExAgent.new(
        model:
          model([
            fn _, _ -> gate(owner, :model, "last") end,
            fn messages, _ ->
              send(owner, {:next_turn, users(messages)})
              "next"
            end
          ])
      )

    server = start_supervised!({Server, agent: agent})
    turn = Task.async(fn -> Server.chat(server, "one") end)
    assert_receive {:model, worker}, 5000
    handle = :sys.get_state(server).current.steering
    correction = collect(handle, fn -> Server.steer_run(server, handle.run_id, "too late") end, 1)
    assert {:ok, _} = Server.steer(server, "two")
    send(worker, :release)
    assert {:ok, _} = Task.await(turn)
    assert {:error, :run_not_active} = Task.await(correction)
    assert {:error, :run_not_active} = Steering.correct(handle, "again")
    assert_receive {:next_turn, ["one", "two"]}, 5000
  end

  test "stream supplies corrections together to compaction before Plan and emits both receipts" do
    owner = self()

    call = %Part.ToolCall{tool_name: "write_todos", tool_call_id: "p", args: %{"items" => []}}

    plan =
      Test.stream(
        [
          tool_call_delta: %{index: 0, name: "write_todos", fragment: ~s({"items":)},
          await: fn -> gate(owner, :model, :ok) end,
          tool_call_delta: %{index: 0, fragment: "[]}"},
          usage: %Message.Usage{input_tokens: 1, output_tokens: 1}
        ],
        {:finish, Message.new_response([call], finish_reason: :tool_calls)}
      )

    compaction =
      Compaction.capability(Compaction.Summary,
        keep_recent: 0,
        threshold_tokens: 0,
        summarize: fn _ -> "summary" end
      )

    agent =
      ExAgent.new(
        model:
          model([
            plan,
            fn messages, _ ->
              send(owner, {:projection, users(messages)})
              "done"
            end
          ]),
        capabilities: [compaction, Plan.capability()]
      )

    run =
      Task.async(fn ->
        Enum.to_list(ExAgent.run_stream(agent, "go", [tool_call_deltas: true] ++ opts(owner)))
      end)

    assert_receive {:handle, handle}, 5000
    assert_receive {:model, worker}, 5000
    a = enqueue(handle, "amend A", 1)
    b = enqueue(handle, "amend B", 2)
    send(worker, :release)
    assert {:ok, a} = Task.await(a)
    assert {:ok, b} = Task.await(b)
    elements = Task.await(run)
    assert for({:tool_call_delta, d} <- elements, do: d.fragment) == [~s({"items":), "[]}"]
    assert for({:steering_applied, data} <- elements, do: data) == [a, b]
    assert {:result, result} = List.last(elements)
    assert users(result.messages) == ["go", "amend A", "amend B"]
    assert_receive {:projection, projected}

    assert ["amend A", "amend B", "Current run checklist (task data):\n[]"] =
             Enum.take(projected, -3)
  end

  test "bounds count including the drained batch, bounds UTF-8 text and detaches binary slices" do
    owner = self()

    guard =
      Guardrail.input("wait", fn
        "A" -> gate(owner, :applying, :ok)
        _ -> :ok
      end)

    agent = ExAgent.new(model: model(["done"]), capabilities: [guard])

    run =
      Task.async(fn ->
        ExAgent.run(agent, "go",
          on_steering: fn handle ->
            send(owner, {:handle, handle})
            gate(owner, :open, :ok)
          end
        )
      end)

    assert_receive {:handle, handle}, 5000
    assert_receive {:open, worker}, 5000
    assert {:error, :invalid_prompt} = Steering.correct(handle, <<255>>)

    assert {:error, {:input_too_large, %{bytes: 16_385, limit: 16_384}}} =
             Steering.correct(handle, :binary.copy("x", 16_385))

    slice = binary_part(:binary.copy("z", 1_000_000), 0, 16_384)

    tasks =
      for {text, i} <- Enum.with_index(["A", slice | Enum.map(3..8, &to_string/1)], 1),
          do: enqueue(handle, text, i)

    assert {_, stored, _} =
             Enum.find(:sys.get_state(handle.pid).pending, fn {_, t, _} -> t == slice end)

    assert :binary.referenced_byte_size(stored) == byte_size(stored)
    assert {:error, :queue_full} = Steering.correct(handle, "extra")
    send(worker, :release)
    assert_receive {:applying, guard_worker}, 5000
    assert {:error, :queue_full} = Steering.correct(handle, "still full")
    send(guard_worker, :release)
    assert Enum.all?(Task.await_many(tasks), &match?({:ok, %{step: 1}}, &1))
    assert {:ok, result} = Task.await(run)
    assert length(users(result.messages)) == 9
  end

  test "a tripped correction refuses the entire batch before history, hooks or model IO" do
    owner = self()

    guard =
      Guardrail.input("policy", fn
        "private" -> {:tripwire, "blocked"}
        _ -> :ok
      end)

    agent =
      ExAgent.new(
        model:
          model([
            fn _, _ ->
              send(owner, :model_called)
              "bad"
            end
          ]),
        capabilities: [guard]
      )

    run =
      Task.async(fn ->
        ExAgent.run_stream(agent, "go",
          on_steering: fn handle ->
            send(owner, {:handle, handle})
            gate(owner, :open, :ok)
          end
        )
        |> Enum.to_list()
      end)

    assert_receive {:handle, handle}, 5000
    assert_receive {:open, worker}, 5000
    a = enqueue(handle, "okay", 1)
    b = enqueue(handle, "private", 2)
    send(worker, :release)
    reason = {:guardrail_tripped, "policy", :input, "blocked"}
    assert [{:error, ^reason}, {:error, ^reason}] = Task.await_many([a, b])
    elements = Task.await(run)
    assert {:error, %RunError{reason: ^reason, partial: partial}} = List.last(elements)
    assert users(partial.messages) == ["go"]
    assert {:guardrail_tripped, %{stage: :input, name: "policy", step: 1}} in elements
    refute Enum.any?(elements, &match?({:steering_applied, _}, &1))
    refute_received :model_called
  end

  test "durable run and resume refuse steering before access to a store or opening a handle" do
    options = [continuation: %{}] ++ opts(self())
    agent = ExAgent.new(model: %Test{})
    reason = {:unsupported, :continuation_steering}
    assert {:error, %RunError{reason: ^reason}} = ExAgent.run(agent, "go", options)

    assert [error: %RunError{reason: ^reason}] =
             Enum.to_list(ExAgent.run_stream(agent, "go", options))

    assert {:error, %RunError{reason: ^reason}} = ExAgent.resume(agent, %{}, options)

    assert [error: %RunError{reason: ^reason}] =
             Enum.to_list(ExAgent.resume_stream(agent, %{}, options))

    refute_received {:handle, _}
    assert_raise ArgumentError, fn -> ExAgent.run_stream(agent, "go", on_steering: self()) end
  end

  test "a durable Server rejects steering without mutating the record" do
    alias ExAgent.Store
    store = Store.scoped({Store.ETS, ExAgent.Store.ETS}, "steering")
    agent = ExAgent.new(model: %Test{})
    binding = %{"id" => "steering", "version" => "1"}

    config = %{
      durability: :ephemeral,
      lease_ms: 60_000,
      expires_at: nil,
      definition: binding,
      policy: binding,
      model_ref: binding,
      model_codec: %{
        dump: fn m -> {:ok, m.index} end,
        load: fn m, i -> {:ok, %{m | index: i}} end
      }
    }

    server =
      start_supervised!(
        {Server,
         agent: agent, store: store, namespace: "steering", agent_id: "c7", continuation: config}
      )

    assert {:error, {:unsupported, :continuation_steering}} =
             Server.steer_run(server, "id", "change")

    assert {:error, :not_found} = Store.load_record(store, :agent, "c7")
  end

  test "a correction larger than remaining history cannot enter partial history or reach the model" do
    owner = self()

    agent =
      ExAgent.new(
        model:
          model([
            fn _, _ ->
              send(owner, :model_called)
              "bad"
            end
          ]),
        max_history_bytes: 2048
      )

    run =
      Task.async(fn ->
        ExAgent.run(agent, "go",
          on_steering: fn handle ->
            send(owner, {:handle, handle})
            gate(owner, :open, :ok)
          end
        )
      end)

    assert_receive {:handle, handle}, 5000
    assert_receive {:open, worker}, 5000
    correction = enqueue(handle, :binary.copy("x", 2048), 1)
    send(worker, :release)

    assert {:error, {:retention_limit_exceeded, %{boundary: :history, limit: 2048}} = reason} =
             Task.await(correction)

    assert {:error, %RunError{reason: ^reason, partial: result}} = Task.await(run)
    assert users(result.messages) == ["go"]
    refute_received :model_called
  end

  test "an aborted Server run releases waiters and a dead handle cannot reach its successor" do
    owner = self()

    request =
      Test.stream(
        [text_delta: "draft", await: fn -> gate(owner, :model, :ok) end],
        {:finish, Message.new_response([%Part.Text{content: "done"}], finish_reason: :stop)}
      )

    agent = ExAgent.new(model: model([request]))
    server = start_supervised!({Server, agent: agent})
    {:ok, _} = Server.send_message(server, "first", stream_text: true)
    assert_receive {:model, _}, 5000
    old = :sys.get_state(server).current.steering
    assert {:ok, %{items: events}} = Server.events_since(server, nil)
    assert Enum.any?(events, &match?(%Event{type: :text_delta, payload: %{text: "draft"}}, &1))
    waiter = enqueue(old, "dropped", 1)
    assert :ok = Server.abort_run(server, old.run_id)
    assert {:error, :run_not_active} = Task.await(waiter)
    {:ok, _} = Server.send_message(server, "second", stream_text: true)
    assert_receive {:model, worker}, 5000
    assert {:error, :run_not_active} = Server.steer_run(server, old.run_id, "late")
    assert {:error, :run_not_active} = Steering.correct(old, "late")
    send(worker, :release)
  end

  test "parent and child handles address only their own request boundary" do
    owner = self()

    child =
      ExAgent.new(
        model:
          model([
            fn messages, _ ->
              send(owner, {:child, users(messages)})
              "child done"
            end
          ])
      )

    tool =
      Tool.new(
        name: "delegate",
        parameters_json_schema: %{"type" => "object"},
        call: fn ctx, _ ->
          {:ok, result} =
            ExAgent.run_child(ctx, child, "child task",
              on_steering: fn handle ->
                send(owner, {:child_handle, handle})
                gate(owner, :child_open, :ok)
              end
            )

          result.output
        end
      )

    parent =
      ExAgent.new(
        tools: [tool],
        model:
          model([
            {:tool_calls, [%Part.ToolCall{tool_name: "delegate", tool_call_id: "d", args: %{}}]},
            fn messages, _ ->
              send(owner, {:parent, users(messages)})
              "done"
            end
          ])
      )

    run =
      Task.async(fn ->
        Enum.to_list(ExAgent.run_stream(parent, "root", [child_events: :all] ++ opts(owner)))
      end)

    assert_receive {:handle, root}, 5000
    assert_receive {:child_handle, child_handle}, 5000
    assert_receive {:child_open, worker}, 5000
    a = enqueue(root, "for parent", 1)
    b = enqueue(child_handle, "for child", 1)
    send(worker, :release)
    assert {:ok, %{step: 2} = root_ack} = Task.await(a)
    assert {:ok, %{step: 1} = child_ack} = Task.await(b)
    elements = Task.await(run)
    assert {:result, _} = List.last(elements)
    assert {:steering_applied, root_ack} in elements

    assert Enum.any?(elements, fn
             {:child, %{run_id: id, parent_run_id: parent}, {:steering_applied, ^child_ack}} ->
               id == child_handle.run_id and parent == root.run_id

             _ ->
               false
           end)

    assert_received {:child, ["child task", "for child"]}
    assert_received {:parent, ["root", "for parent"]}
  end

  test "a lost run owner reports an interrupted batch separately from pending corrections" do
    owner = self()

    guard =
      Guardrail.input("wait", fn
        "claimed" -> gate(owner, :checking, :ok)
        _ -> :ok
      end)

    agent = ExAgent.new(model: %Test{}, capabilities: [guard])

    worker =
      spawn(fn ->
        ExAgent.run(agent, "go",
          on_steering: fn handle ->
            send(owner, {:handle, handle})
            gate(owner, :open, :ok)
          end
        )
      end)

    assert_receive {:handle, handle}, 5000
    assert_receive {:open, ^worker}, 5000
    claimed = enqueue(handle, "claimed", 1)
    send(worker, :release)
    assert_receive {:checking, _}, 5000
    pending = enqueue(handle, "later", 1)
    Process.exit(worker, :kill)
    assert {:error, :result_unconfirmed} = Task.await(claimed)
    assert {:error, :run_not_active} = Task.await(pending)
  end

  test "loss of a mailbox during final model IO cannot erase the model outcome" do
    owner = self()
    agent = ExAgent.new(model: model([fn _, _ -> gate(owner, :model, "observed") end]))
    task = Task.async(fn -> ExAgent.run(agent, "go", opts(owner)) end)
    assert_receive {:handle, handle}, 5000
    assert_receive {:model, worker}, 5000
    Process.exit(handle.pid, :kill)
    send(worker, :release)
    assert {:ok, %{output: "observed", request_count: 1}} = Task.await(task)
  end
end
