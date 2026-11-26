defmodule ExAgent.RunRetentionLifecycleTest do
  use ExUnit.Case, async: true
  alias ExAgent.{ExecutionScope, Models.Test, Retention}
  alias ExAgent.Message.{Part, Usage}

  defmodule ReplaceParts do
    use ExAgent.Capability
    defstruct [:bytes, :tool]

    def after_model_request(cap, response, _, _) do
      data = :binary.copy("x", cap.bytes)

      part =
        if cap.tool do
          %Part.ToolCall{tool_name: "echo", tool_call_id: "one", args: %{"data" => data}}
        else
          %Part.Text{content: data}
        end

      {:ok, %{response | parts: [part]}}
    end
  end

  for {boundary, history, payload, bytes, tool} <- [
        {:hook, 16_384, 8192, 262_144, false},
        {:response, 524_288, 8192, 262_144, false},
        {:history, 264_600, 264_600, 262_144, true}
      ] do
    test "a hook rejected at #{boundary} releases its candidate before terminal progress" do
      agent =
        ExAgent.new(
          model: %Test{},
          max_history_bytes: unquote(history),
          max_payload_bytes: unquote(payload),
          capabilities: [%ReplaceParts{bytes: unquote(bytes), tool: unquote(tool)}]
        )

      parent = self()

      task =
        Task.async(fn ->
          ExAgent.run(agent, "go",
            on_progress: fn
              %{status: :failed, messages: confirmed} ->
                send(parent, {:failed_progress, Retention.history_bytes(confirmed)})

                receive do
                  :continue -> :ok
                end

              _ ->
                :ok
            end
          )
        end)

      assert_receive {:failed_progress, confirmed_bytes}, 5000
      assert confirmed_bytes < 8192
      retained = binary_bytes(task.pid)
      send(task.pid, :continue)

      assert {:error, %{reason: {:retention_limit_exceeded, %{boundary: unquote(boundary)}}}} =
               Task.await(task)

      assert retained < 16_384
    end
  end

  test "stored reports own nested binary keys and values through duplicate delivery and restore" do
    model = %Test{}
    root = scope("root")
    {:ok, child} = ExecutionScope.join(root, "child", model, estimate_cost: fn _ -> 2 end)

    for i <- 1..3 do
      backing = :binary.copy(<<i>>, 524_288)
      label = binary_part(backing, 17, 97)
      details = %{label => [label]}
      usage = %Usage{input_tokens: i, output_tokens: 0, details: details}
      id = "m#{i}"
      :ok = ExecutionScope.admit_request(child, id, model)
      :ok = ExecutionScope.record_usage(child, id, usage, true)
      :ok = ExecutionScope.finish_request(child, id)
      assert :ok = ExecutionScope.record_usage(child, id, usage, true)
    end

    assert {:ok, tree} = ExecutionScope.export_tree(root)
    assert length(tree["operations"]) == 3

    for op <- tree["operations"] do
      report = op["terminal_usage"]
      label = :binary.copy(<<report["input_tokens"]>>, 97)
      assert report["details"] == %{label => [label]}
      assert op["ancestors"]["root"]["details"] == report["details"]
      assert op["ancestors"]["child"]["accounting"]["cost"]["cents"] == 2
    end

    assert binary_bytes(root.pid) < 3 * Retention.usage_bytes()

    copy = scope("root")
    {:ok, _} = ExecutionScope.join(copy, "child", model, [])
    # Simulate a decoded checkpoint whose evidence shares a larger input buffer.
    [first | rest] = tree["operations"]
    key = hd(Map.keys(first["terminal_usage"]["details"]))
    slice = binary_part(:binary.copy(key, 8192), 0, byte_size(key))
    first = put_in(first, ["terminal_usage", "details"], %{slice => [slice]})
    assert :ok = ExecutionScope.restore_tree(copy, %{tree | "operations" => [first | rest]})
    assert {:ok, ^tree} = ExecutionScope.export_tree(copy)
    assert binary_bytes(copy.pid) < 3 * Retention.usage_bytes()
  end

  test "owner death settles only its requests and preserves partial charges at every ancestor" do
    root = scope("root")
    model = %Test{label: :binary.copy("m", 524_288)}

    {owner, monitor} =
      spawn_monitor(fn ->
        receive do
          :stop -> :ok
        end
      end)

    {:ok, child} =
      ExecutionScope.join_for(root, "child", model, [estimate_cost: fn _ -> 0.1 end], owner)

    :ok = ExecutionScope.admit_request(root, "other", %Test{})

    for id <- ["partial", "unknown", "final"] do
      :ok = ExecutionScope.admit_request(child, id, model)
    end

    usage = %Usage{input_tokens: 3, output_tokens: 1}
    :ok = ExecutionScope.record_usage(child, "partial", usage)
    :ok = ExecutionScope.record_usage(child, "final", usage, true)
    assert {:ok, before_close} = ExecutionScope.snapshot(child)
    assert binary_bytes(root.pid) >= byte_size(model.label)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :killed}
    await_close(child)

    state = :sys.get_state(root.pid)
    assert state.nodes[root.token].open == MapSet.new(["other"])
    assert state.nodes[child.token].open == MapSet.new()
    assert binary_bytes(root.pid) < 16_384
    assert {:ok, ^before_close} = ExecutionScope.snapshot(child)
    assert before_close.usage_status == :partial
    assert before_close.usage.input_tokens == 6
    assert before_close.usage.accounting["cost"]["subtotal_cents"] == 0.2
    assert is_nil(before_close.cost_cents)

    assert {:ok, %{usage: %{input_tokens: nil, output_tokens: nil}}} =
             ExecutionScope.request_snapshot(child, "unknown")

    assert {:ok, %{usage_status: :complete}} = ExecutionScope.request_snapshot(child, "final")

    assert {:error, :request_already_finalized} =
             ExecutionScope.record_usage(child, "partial", %{usage | input_tokens: 4}, true)

    assert :ok = ExecutionScope.finish_run(child)
    assert :ok = ExecutionScope.finish_request(child, "final")
    assert {:ok, ^before_close} = ExecutionScope.snapshot(child)
    assert {:ok, tree} = ExecutionScope.export_tree(root)

    for handle <- [root, child] do
      fold =
        for op <- tree["operations"], u = op["ancestors"][handle.run_id], do: Usage.from_map!(u)

      assert {:ok, snapshot} = ExecutionScope.snapshot(handle)
      assert :erlang.term_to_binary(snapshot.usage) == :erlang.term_to_binary(Usage.sum(fold))
    end
  end

  test "a finished delegated run releases approval and pricing closures while its quote remains readable" do
    root = scope("root")
    parent = %{execution_scope: root, run_id: root.run_id, root_run_id: root.run_id}
    price_table = :binary.copy(<<42>>, 262_144)
    approvals = :binary.copy(<<1>>, 262_144)

    opts = [
      estimate_cost: fn u -> :binary.at(price_table, u.input_tokens) end,
      approve: fn _ -> if :binary.first(approvals) == 1, do: :approve, else: :deny end
    ]

    assert {:ok, child} =
             ExAgent.run_child(
               parent,
               ExAgent.new(
                 model: %Test{usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1}}
               ),
               "go",
               opts
             )

    assert {:ok, %{"operations" => [operation]}} = ExecutionScope.export_tree(root)
    assert operation["ancestors"][child.run_id]["accounting"]["cost"]["cents"] == 42
    assert binary_bytes(root.pid) < Retention.usage_bytes()
  end

  defp scope(id) do
    {:ok, root} = ExecutionScope.start(id, %Test{}, [])
    on_exit(fn -> ExecutionScope.stop(root) end)
    root
  end

  defp binary_bytes(pid) do
    :erlang.garbage_collect(pid)
    {:binary, refs} = Process.info(pid, :binary)
    refs |> Enum.uniq_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)) |> Enum.sum()
  end

  defp await_close(child, attempts \\ 200)

  defp await_close(child, attempts) do
    case ExecutionScope.check(child) do
      {:error, :execution_scope_closed} ->
        :ok

      :ok ->
        assert attempts > 0, "the owner monitor did not close its node"
        Process.sleep(5)
        await_close(child, attempts - 1)
    end
  end
end
