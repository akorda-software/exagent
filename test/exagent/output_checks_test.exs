defmodule ExAgent.OutputChecksTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Catalog, Guardrail, ModelRetry, Output, RunContext, RunError, RunEvent}
  alias ExAgent.Continuation.Frame
  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.Run.Loop

  @event [:exagent, :output, :checks]
  @schema %{type: "object", properties: %{value: %{type: "integer"}}, required: ["value"]}

  test "checks see the output function's accepted value and report content-free counts" do
    owner = self()
    name = "output checks #{System.unique_integer([:positive])}"
    observe(name)
    message = String.duplicate("🧾", 300)

    output =
      Output.function("finish", @schema, fn %{"value" => 17}, _ctx ->
        {:ok, %{"derived" => 34}}
      end)

    checks = [
      correct: {:pure, fn %{"derived" => 34} -> :ok end},
      missing: fn %{"derived" => 34}, %RunContext{run_id: id} ->
        send(owner, {:check_ctx, id})
        {:fail, message}
      end,
      raised: fn _, _ -> raise("invalid check " <> message) end,
      retry: {:pure, fn _ -> raise ModelRetry, "try again" end},
      wrong: {:pure, fn _ -> {:fail, :bad} end},
      invalid_utf8: {:pure, fn _ -> {:fail, <<255, ?a>>} end},
      exited: fn _, _ -> exit(:check_exit) end,
      thrown: fn _, _ -> throw(:check_throw) end
    ]

    agent =
      ExAgent.new(
        model: tool_model(),
        output: output,
        output_checks: checks,
        name: name,
        capabilities: [
          Guardrail.output("derived", fn
            %{"derived" => 34} ->
              send(owner, :guard_passed)
              :ok
          end)
        ]
      )

    assert {:ok, result} =
             ExAgent.run_internal(agent, "calculate", on_event: &send(owner, &1))

    assert result.output == %{"derived" => 34}
    assert result.request_count == 1
    assert result.output_name == "finish"
    id = result.run_id

    # The guard was applied before the first context-aware check.
    assert [:guard_passed, {:check_ctx, ^id}] =
             for(
               message <- elem(Process.info(self(), :messages), 1),
               message == :guard_passed or match?({:check_ctx, _}, message),
               do: message
             )

    assert %{status: :passed, message: nil} = result.output_checks.correct
    assert %{status: :failed, message: bounded} = result.output_checks.missing
    assert bounded == String.duplicate("🧾", 128)
    assert %{status: :failed, message: "?a"} = result.output_checks.invalid_utf8
    assert %{status: :error, message: error} = result.output_checks.raised
    assert error =~ "invalid check"
    assert String.valid?(error) and byte_size(error) <= 512
    assert %{status: :error, message: "try again"} = result.output_checks.retry
    assert %{status: :error, message: _} = result.output_checks.wrong
    assert %{status: :error, message: "exit: :check_exit"} = result.output_checks.exited
    assert %{status: :error, message: "throw: :check_throw"} = result.output_checks.thrown

    assert_received {@event, %{total: 8, passed: 1, failed: 2, error: 5}, metadata}

    assert metadata == %{
             agent: name,
             run_id: id,
             root_run_id: id,
             attempt_id: result.attempt_id,
             mode: :tool,
             failed_checks: [:missing, :invalid_utf8],
             error_checks: [:raised, :retry, :wrong, :exited, :thrown]
           }

    refute_received {@event, _, _}

    assert_received %RunEvent{type: :run_finished, data: data}
    refute Map.has_key?(data, :output_checks)
  end

  test "no checks leaves nil and a rejected guard does not execute checks" do
    owner = self()
    name = "guard output checks #{System.unique_integer([:positive])}"
    observe(name)
    agent = ExAgent.new(model: %TestModel{script: ["done"]}, name: name)
    assert {:ok, %{output: "done", output_checks: nil}} = ExAgent.run(agent, "go")

    denied =
      ExAgent.new(
        model: agent.model,
        name: name,
        capabilities: [Guardrail.output("veto", fn _ -> {:tripwire, "denied"} end)],
        output_checks: [
          unreached: fn _, _ ->
            send(owner, :check_called)
            :ok
          end
        ]
      )

    assert {:error, %RunError{partial: %{output_checks: nil}}} = ExAgent.run(denied, "go")
    refute_received :check_called
    refute_received {@event, _, _}
  end

  test "stream cancellation escapes a check" do
    agent =
      ExAgent.new(
        model: %TestModel{script: ["done"]},
        output_checks: [cancel: {:pure, fn _ -> throw(:exagent_stream_cancelled) end}]
      )

    assert {:error, %RunError{reason: :cancelled, partial: %{output_checks: nil}}} =
             ExAgent.run(agent, "go")
  end

  test "check validation runs on construction, run and catalogue boundaries" do
    agent = ExAgent.new(model: "test")
    pure = {:pure, fn _ -> :ok end}
    config = agent_binding()

    for checks <- [
          nil,
          %{check: pure},
          [{"check", pure}],
          [{nil, pure}],
          [one: pure, one: pure],
          [arity: fn _ -> :ok end],
          [arity: {:pure, fn _, _ -> :ok end}],
          [{:head, pure} | :tail]
        ] do
      assert_raise ArgumentError, ~r/:output_checks/, fn ->
        ExAgent.new(model: "test", output_checks: checks)
      end

      changed = %{agent | output_checks: checks}
      assert_raise ArgumentError, ~r/:output_checks/, fn -> ExAgent.run(changed, "go") end

      assert_raise ArgumentError, ~r/:output_checks/, fn ->
        Catalog.new([{config.definition, changed, config}])
      end
    end
  end

  test "checks affect the catalogue fingerprint but not the continuation output descriptor" do
    config = agent_binding()
    agent = ExAgent.new(model: "test")
    named = %{agent | output_checks: [metadata: {:pure, fn _ -> :ok end}]}
    renamed = %{named | output_checks: [renamed: named.output_checks[:metadata]]}
    opts = config |> Map.take([:policy, :model_ref, :model_codec]) |> Map.to_list()
    opts = Keyword.put(opts, :id, config.definition["id"])

    assert Frame.output_descriptor(Loop.parameters(agent, [])) ==
             Frame.output_descriptor(Loop.parameters(named, []))

    versions =
      for definition <- [agent, named, renamed] do
        assert {:ok, %{"version" => version}} =
                 Catalog.fingerprint(Keyword.put(opts, :agent, definition))

        version
      end

    assert length(Enum.uniq(versions)) == 3
  end

  def forward(event, measures, %{agent: name} = metadata, {owner, name}),
    do: send(owner, {event, measures, metadata})

  def forward(_, _, _, _), do: :ok

  defp observe(name) do
    id = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(id, @event, &__MODULE__.forward/4, {self(), name})
    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp tool_model do
    call = %ToolCall{tool_name: "finish", tool_call_id: "output", args: %{"value" => 17}}
    %TestModel{script: [{:tool_calls, [call]}]}
  end

  defp agent_binding do
    ref = %{"id" => "checks", "version" => "1"}

    %{
      definition: ref,
      policy: ref,
      model_ref: ref,
      model_codec: %{dump: &Map.from_struct/1, load: &Map.merge/2}
    }
  end
end
