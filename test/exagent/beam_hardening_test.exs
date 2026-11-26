defmodule ExAgent.BeamHardeningTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog

  alias ExAgent.{Tool}
  alias ExAgent.Message.Part

  test "application startup leaves HTTP pooling to the transports" do
    assert is_pid(Process.whereis(ExAgent.Supervisor))
    refute Process.whereis(ExAgent.Finch)
    assert is_pid(Process.whereis(ReqLLM.Application.finch_name()))
  end

  describe "parallel tool execution" do
    test "a batch of tool calls all execute, preserving order" do
      # two distinct tools called in one response
      add =
        Tool.new(
          name: "add",
          description: "add",
          parameters_json_schema: %{type: "object"},
          takes_ctx: false,
          call: fn %{"a" => a, "b" => b} -> {:ok, a + b} end
        )

      dup =
        Tool.new(
          name: "dup",
          description: "dup",
          parameters_json_schema: %{type: "object"},
          takes_ctx: false,
          call: fn %{"x" => x} -> {:ok, x * 2} end
        )

      model = %ExAgent.Models.Test{
        script: [
          {:tool_calls,
           [
             %Part.ToolCall{tool_name: "add", args: %{"a" => 1, "b" => 2}},
             %Part.ToolCall{tool_name: "dup", args: %{"x" => 5}}
           ]},
          "done"
        ]
      }

      agent = ExAgent.new(model: model, tools: [add, dup])

      assert {:ok, %{messages: messages}} = ExAgent.run(agent, "x")

      returns =
        messages
        |> Enum.flat_map(fn
          %ExAgent.Message.Request{parts: parts} ->
            Enum.filter(parts, &match?(%Part.ToolReturn{}, &1))

          _ ->
            []
        end)
        |> Enum.map(&{&1.tool_name, &1.content})

      assert returns == [{"add", 3}, {"dup", 10}]
    end

    test "a tool that exceeds tool_timeout terminates with an unknown outcome" do
      slow =
        Tool.new(
          name: "slow",
          description: "sleeps",
          parameters_json_schema: %{type: "object"},
          takes_ctx: false,
          call: fn _ ->
            Process.sleep(2_000)
            {:ok, "never"}
          end
        )

      model = %ExAgent.Models.Test{
        script: [
          {:tool_calls, [%Part.ToolCall{tool_name: "slow", args: %{}}]},
          "recovered"
        ]
      }

      agent = ExAgent.new(model: model, tools: [slow], tool_timeout: 100, output_retries: 3)

      assert {:error, %ExAgent.RunError{partial: %{messages: messages, model: %{index: 1}}}} =
               ExAgent.run(agent, "x")

      # The model is not asked to replay an effect whose outcome is unknown.
      assert Enum.any?(
               messages,
               fn
                 %ExAgent.Message.Request{parts: parts} ->
                   Enum.any?(
                     parts,
                     &match?(%Part.ToolReturn{tool_name: "slow", status: :unknown}, &1)
                   )

                 _ ->
                   false
               end
             )
    end
  end

  describe "telemetry" do
    test "tool stop distinguishes worker duration from batch elapsed time after a timeout" do
      owner = self()
      agent_id = "tool-duration-#{System.unique_integer([:positive])}"
      handler = make_ref()

      :ok =
        :telemetry.attach_many(
          handler,
          [[:exagent, :tool, :stop], [:exagent, :model, :request, :start]],
          fn
            [:exagent, :tool, :stop], measurements, %{agent: ^agent_id} = meta, _ ->
              send(owner, {:metric, measurements, meta})

            [:exagent, :model, :request, :start], _, %{agent: ^agent_id} = meta, _ ->
              send(owner, {:request, meta.model_request_id})

            _, _, _, _ ->
              :ok
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      tool =
        Tool.new(
          name: "work",
          takes_ctx: false,
          call: fn args ->
            if args["wait"], do: Process.sleep(:infinity)
            "done"
          end
        )

      calls =
        for {id, name, wait} <- [
              {"fast", "work", false},
              {"blocked", "blocked", false},
              {"slow", "work", true}
            ] do
          %Part.ToolCall{tool_name: name, tool_call_id: id, args: %{"wait" => wait}}
        end

      model = %ExAgent.Models.Test{script: [{:tool_calls, calls}]}

      agent =
        ExAgent.new(
          name: agent_id,
          model: model,
          tools: [tool, %{tool | name: "blocked"}],
          tool_timeout: 30_000
        )

      permissions = ExAgent.Permissions.new!(rules: [{"blocked", :deny}])

      server =
        start_supervised!({ExAgent.Server, agent: agent, agent_id: agent_id, pubsub: :local})

      :ok =
        ExAgent.PubSub.subscribe({ExAgent.PubSub.Local, []}, ExAgent.Event.agent_topic(agent_id))

      started = System.monotonic_time(:millisecond)

      assert {:error,
              %{
                reason: {:tool_execution_failed, "work", {:exit, :timeout}},
                partial: %{run_id: run_id}
              }} =
               ExAgent.Server.chat(server, "go",
                 deadline: started + 300,
                 permissions: permissions
               )

      elapsed = System.monotonic_time(:millisecond) - started
      assert_received {:request, request_id}

      for {id, status, measured?} <- [
            {"fast", :succeeded, true},
            {"blocked", :denied, true},
            {"slow", :unknown, false}
          ] do
        success? = status == :succeeded
        reference = ExAgent.Tool.Identity.call_ref(run_id, request_id, id)

        assert_received {:metric, %{duration: duration},
                         %{
                           call_ref: ^reference,
                           status: ^status,
                           success: ^success?,
                           duration_measured: ^measured?
                         }}

        # Event v2 carries the status alone; `success` is derived telemetry.
        assert_received {:exagent_event,
                         %{
                           type: :tool_call_finished,
                           payload:
                             %{
                               call_ref: ^reference,
                               status: ^status,
                               duration_ms: ms,
                               duration_measured: ^measured?
                             } = payload
                         }}

        refute Map.has_key?(payload, :success)

        assert ms == System.convert_time_unit(duration, :native, :millisecond)
        assert ms in 0..elapsed
        if id == "slow", do: assert(ms > 0)
      end
    end

    test "emits run start/stop and tool stop events" do
      parent = self()
      ref = make_ref()
      name = "beam-telemetry-#{System.unique_integer([:positive])}"
      handler = "test-#{inspect(ref)}"

      :ok =
        :telemetry.attach_many(
          handler,
          [[:exagent, :run, :start], [:exagent, :run, :stop], [:exagent, :tool, :stop]],
          fn event, measurements, metadata, _ ->
            send(parent, {ref, event, measurements, metadata})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      add =
        Tool.new(
          name: "add",
          description: "add",
          parameters_json_schema: %{type: "object"},
          takes_ctx: false,
          call: fn %{"a" => a, "b" => b} -> {:ok, a + b} end
        )

      model = %ExAgent.Models.Test{
        script: [
          {:tool_calls, [%Part.ToolCall{tool_name: "add", args: %{"a" => 1, "b" => 2}}]},
          "done"
        ]
      }

      agent = ExAgent.new(model: model, tools: [add], name: name)

      capture_log(fn ->
        {:ok, %{usage: usage}} = ExAgent.run(agent, "go")

        # telemetry is global: keep only THIS run's unique agent identity so
        # concurrently-running tests' emissions don't pollute the assertions.
        mine =
          receive_all(ref)
          |> Enum.filter(fn {^ref, _e, _m, meta} -> Map.get(meta, :agent) == name end)

        events = Enum.map(mine, fn {^ref, e, _m, _meta} -> e end)

        assert [:exagent, :run, :start] in events
        assert [:exagent, :run, :stop] in events
        assert [:exagent, :tool, :stop] in events

        {_, %{usage: ^usage}} =
          Enum.find(mine, fn
            {^ref, [:exagent, :run, :stop], _m, _meta} -> true
            _ -> false
          end)
          |> then(fn {^ref, [:exagent, :run, :stop], _m, meta} -> {:run, meta} end)
      end)
    end
  end

  defp receive_all(ref), do: receive_all(ref, [])

  defp receive_all(ref, acc) do
    receive do
      {^ref, _, _, _} = msg -> receive_all(ref, [msg | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
