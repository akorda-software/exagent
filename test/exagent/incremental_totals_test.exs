defmodule ExAgent.IncrementalTotalsTest do
  use ExUnit.Case, async: true
  alias ExAgent.{ExecutionScope, Message, Retention}
  alias ExAgent.Message.{Part, Usage}
  alias ExAgent.Models.Test

  # Use the old left fold over the actual map key type and iterator order,
  # including both sides of the VM's 32-key representation change.
  test "long runs retain byte-identical published and persisted prices" do
    for prices <- [[0, 0.25, 1.5, 2], [0.1, 0.2, 1.0e16, 1.0, 0.3], [-0.0, 0, 0.0]] do
      price = fn usage -> Enum.at(prices, rem(usage.input_tokens, length(prices))) end
      model = %Test{}
      {:ok, scope} = ExecutionScope.start("priced", model, estimate_cost: price)

      try do
        Enum.reduce(1..200, %{}, fn i, amounts ->
          report = %Usage{
            input_tokens: i,
            output_tokens: 1,
            details: %{"cached_tokens" => rem(i, 4)}
          }

          id = "op-#{i}"
          assert :ok = ExecutionScope.admit_request(scope, id, model)
          assert :ok = ExecutionScope.record_usage(scope, id, report, true)
          assert :ok = ExecutionScope.finish_request(scope, id)
          expected = Usage.with_cost(report, price.(report), "estimator")
          amounts = Map.put(amounts, id, expected)

          if i in [1, 2, 16, 31, 32, 33, 100, 199, 200] do
            reference = Usage.sum(for {_, u} <- amounts, do: u)
            assert {:ok, snapshot} = ExecutionScope.snapshot(scope)
            assert :erlang.term_to_binary(snapshot.usage) == :erlang.term_to_binary(reference)

            assert Jason.encode!(snapshot.cost_cents) ==
                     Jason.encode!(Usage.estimated_cost(reference))

            assert {:ok, tree} = ExecutionScope.export_tree(scope)

            for op <- tree["operations"] do
              ["model", key] = op["id"]
              saved = op["ancestors"]["priced"]
              assert Jason.encode!(saved) == Jason.encode!(Usage.to_map(amounts[key]))
            end
          end

          amounts
        end)
      after
        ExecutionScope.stop(scope)
      end
    end
  end

  test "published C7 ledgers preserve every ancestor's price bytes through restore and export" do
    for id <- ~w(agent tree sequence flow flow-merge receipts) do
      data =
        Path.join([__DIR__, "../fixtures/published-2.3.0", id <> ".json"])
        |> File.read!()
        |> Jason.decode!()

      saved = get_in(data, ~w(execution progress runtime scope))
      root_id = saved["root_run_id"]
      {:ok, root} = ExecutionScope.start(root_id, %Test{}, [])

      try do
        handles =
          for {id, node} <- saved["nodes"], id != root_id, into: %{root_id => root} do
            assert node["parent_run_id"] == root_id
            {:ok, child} = ExecutionScope.join(root, id, %Test{}, [])
            {id, child}
          end

        assert :ok = ExecutionScope.restore_tree(root, saved)
        assert {:ok, actual} = ExecutionScope.export_tree(root)
        operations = &Enum.sort_by(&1["operations"], fn op -> op["id"] end)
        assert Jason.encode!(operations.(actual)) == Jason.encode!(operations.(saved))

        for {id, handle} <- handles do
          usages = for op <- saved["operations"], u = op["ancestors"][id], do: Usage.from_map!(u)
          assert {:ok, snapshot} = ExecutionScope.snapshot(handle)

          assert Jason.encode!(Usage.to_map(snapshot.usage)) ==
                   Jason.encode!(Usage.to_map(Usage.sum(usages)))
        end
      after
        ExecutionScope.stop(root)
      end
    end
  end

  test "checking settled integer charges visits zero historical operations" do
    model = %Test{}
    {:ok, scope} = ExecutionScope.start("counts", model, estimate_cost: fn _ -> 1 end)
    on_exit(fn -> ExecutionScope.stop(scope) end)

    for i <- 1..24 do
      id = "req-#{i}"
      :ok = ExecutionScope.admit_request(scope, id, model)

      :ok =
        ExecutionScope.record_usage(scope, id, %Usage{input_tokens: 1, output_tokens: 2}, true)

      :ok = ExecutionScope.finish_request(scope, id)
    end

    pid = scope.pid
    session = :trace.session_create(:ledger_visits, self(), [])

    try do
      mfa = {ExecutionScope, :priced_usage, 2}
      1 = :trace.function(session, mfa, true, [:local])
      1 = :trace.process(session, pid, true, [:call, :arity])
      assert {:ok, %{cost_cents: 24}} = ExecutionScope.snapshot(scope)
      :ok = ExecutionScope.check_request(scope)
      ref = :trace.delivered(session, pid)
      assert_receive {:trace_delivered, ^pid, ^ref}
      refute_received {:trace, ^pid, :call, ^mfa}
      assert {:ok, _} = ExecutionScope.request_snapshot(scope, "req-1")
      assert_receive {:trace, ^pid, :call, ^mfa}
    after
      :trace.session_destroy(session)
    end
  end

  test "chronological append measures the exact ETF size and binds omission checks to content" do
    a = Message.new_request([%Part.User{content: "hello"}])
    b = Message.new_response([%Part.Text{content: String.duplicate("x", 1024)}])
    omitted = %{b | payload_omitted: Retention.marker(:response, 4096, 1024)}

    Retention.with_history_cache([], fn ->
      messages =
        Enum.reduce(1..100, [], fn i, history ->
          next = Retention.append_message(history, if(rem(i, 2) == 0, do: a, else: b))
          assert Retention.history_bytes(next) == :erlang.external_size(next)
          assert Retention.executable?(next)
          next
        end)

      edited = List.replace_at(messages, 50, omitted)
      refute Retention.executable?(edited)
      assert Retention.executable?(messages)
      refute Retention.executable?(Retention.append_message(messages, omitted))
    end)
  end

  test "adding messages does not recheck the whole chronological prefix at each dispatch" do
    owner = self()

    task =
      Task.async(fn ->
        receive do
          :run -> :ok
        end

        message = Message.new_request([%Part.User{content: "hello"}])
        initial = List.duplicate(message, 16)

        Retention.with_history_cache(initial, fn ->
          Enum.reduce(1..40, initial, fn _, history ->
            next = Retention.append_message(history, message)
            assert Retention.executable?(next)
            next
          end)
        end)

        send(owner, :done)

        receive do
          :stop -> :ok
        end
      end)

    pid = task.pid
    session = :trace.session_create(:prefix_scans, self(), [])

    try do
      Code.ensure_loaded!(Retention)
      mfa = {Retention, :scan_executable?, 1}
      # Match a call with at least two messages. Single appended items are
      # deliberately validated every time.
      1 = :trace.function(session, mfa, [{[[:_, :_ | :_]], [], []}], [:local])
      1 = :trace.process(session, pid, true, [:call, :arity])
      send(pid, :run)
      assert_receive :done, 5000
      ref = :trace.delivered(session, pid)
      assert_receive {:trace_delivered, ^pid, ^ref}, 5000
      assert_received {:trace, ^pid, :call, ^mfa}
      refute_received {:trace, ^pid, :call, ^mfa}
    after
      :trace.session_destroy(session)
      send(pid, :stop)
      Task.await(task)
    end
  end

  defmodule HistoryHook do
    use ExAgent.Capability
    defstruct [:owner]

    def before_tool_call(cap, call, ctx) do
      send(cap.owner, {:hook_history, ctx.messages})
      {:ok, call}
    end
  end

  test "an args-only task drops model history while a context-taking hook receives the canonical list" do
    size = 131_071
    old = Message.new_request([%Part.User{content: :binary.copy("h", size)}])
    call = %Part.ToolCall{tool_name: "read", tool_call_id: "c", args: %{}}
    owner = self()

    tool =
      ExAgent.Tool.new(
        name: "read",
        takes_ctx: false,
        call: fn _ ->
          :erlang.garbage_collect()
          {:binary, refs} = Process.info(self(), :binary)
          send(owner, {:history_binary, Enum.any?(refs, &(elem(&1, 1) == size))})
          "ok"
        end
      )

    for hooks <- [[], [%HistoryHook{owner: owner}]] do
      agent =
        ExAgent.new(
          model: %Test{script: [{:tool_calls, [call]}, "done"]},
          tools: [tool],
          capabilities: hooks
        )

      assert {:ok, %{output: "done", messages: messages}} =
               ExAgent.run(agent, "go", message_history: [old])

      if hooks == [] do
        assert_received {:history_binary, false}
      else
        assert_received {:hook_history, history}
        assert history === Enum.take(messages, 3)
        assert_received {:history_binary, true}
      end
    end
  end
end
