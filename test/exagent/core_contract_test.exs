defmodule ExAgent.CoreContractTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Message, Model, RequestError, RunError, Tool, UsageLimits}
  alias ExAgent.Message.{Part, Response, Usage}
  alias ExAgent.Models.Test, as: TestModel

  defmodule Script do
    @behaviour ExAgent.Model
    defstruct [:owner, index: 0, script: [], supports_tools: true]
    @impl true
    def model_name(_), do: "script"
    @impl true
    def system(_), do: "test"

    @impl true
    def profile(model),
      do: %ExAgent.ModelProfile{
        supports_tools: model.supports_tools,
        supports_json_schema_output: false
      }

    @impl true
    def request(model, _messages, _settings, _params) do
      if model.owner, do: send(model.owner, {:request, model.index})

      case Enum.at(model.script, model.index) do
        {:error, reason} -> {:error, reason}
        %Response{} = response -> {:ok, response, %{model | index: model.index + 1}}
      end
    end

    @impl true
    def request_stream(model, messages, settings, params) do
      case request(model, messages, settings, params) do
        {:ok, response, next} ->
          [{:text_delta, Response.text(response)}, {:response, response, next}]

        error ->
          [error]
      end
    end
  end

  defmodule Source do
    @behaviour ExAgent.Model
    defstruct [:owner, events: []]
    def model_name(_), do: "source"
    def system(_), do: "test"
    def request(_, _, _, _), do: {:error, :stream_only}

    def request_stream(model, _, _, _) do
      send(model.owner, {:opened, self()})

      Stream.resource(
        fn -> {model.events, 0} end,
        fn
          {[], n} ->
            {:halt, {[], n}}

          {[event | rest], n} ->
            send(model.owner, {:source_event, n})
            {[event], {rest, n + 1}}
        end,
        fn _ -> send(model.owner, {:closed, self()}) end
      )
    end
  end

  defmodule Output do
    use Ecto.Schema
    @primary_key false
    embedded_schema do
      field(:value, :integer)
    end

    def changeset(schema, attrs),
      do:
        schema
        |> Ecto.Changeset.cast(attrs, [:value])
        |> Ecto.Changeset.validate_required([:value])
  end

  defmodule Rewrite do
    use ExAgent.Capability
    defstruct [:name, :args, :id]

    def before_tool_call(cap, call, _),
      do:
        {:ok,
         %{
           call
           | tool_name: cap.name || call.tool_name,
             args: cap.args || call.args,
             tool_call_id: cap.id || call.tool_call_id
         }}
  end

  defmodule AfterFailure do
    use ExAgent.Capability
    defstruct sleep: false
    def after_tool_call(%{sleep: true}, _, _, _), do: Process.sleep(:infinity)
    def after_tool_call(_, _, _, _), do: raise("after effect")
  end

  defmodule AfterRewrite do
    use ExAgent.Capability
    defstruct [:owner, :mode]

    def after_tool_call(cap, part, _call, _ctx) do
      send(cap.owner, {:after_tool_barrier, self(), part})

      receive do
        :continue_after_tool -> :ok
      end

      updated = %{part | content: %{"receipt" => 73, "reviewed" => true}}

      case cap.mode do
        :transform -> {:ok, updated}
        :forged_status -> {:ok, %{updated | status: :failed}}
        :forged_usage -> {:ok, %{updated | usage: %Usage{input_tokens: 999, output_tokens: 888}}}
        :changed_id -> {:ok, %{updated | tool_call_id: "forged-id"}}
        :changed_name -> {:ok, %{updated | tool_name: "forged-name"}}
        :invalid_json -> {:ok, %{updated | content: self()}}
        :throw -> throw(:after_tool_failed)
      end
    end
  end

  defmodule ModelSpy do
    use ExAgent.Capability
    defstruct [:owner]

    def after_model_request(cap, response, req, _ctx) do
      send(cap.owner, {:after_model, response, req.model.index})
      {:ok, response}
    end
  end

  defmodule FailSecondResponse do
    use ExAgent.Capability
    def after_model_request(_, _, %{step: 2}, _), do: raise("second response hook")
    def after_model_request(_, response, _, _), do: {:ok, response}
  end

  test "sync and stream preserve state, usage and successful effect when the next model fails" do
    for stream? <- [false, true] do
      owner = self()

      effect =
        tool("effect", fn _ ->
          send(owner, :effect)
          {:ok, "recorded"}
        end)

      response = response([call("effect")], 5)
      agent = ExAgent.new(model: %Script{script: [response, {:error, :busy}]}, tools: [effect])

      result =
        if stream?,
          do: agent |> ExAgent.run_stream("go") |> Enum.to_list() |> List.last(),
          else: ExAgent.run(agent, "go")

      assert {:error,
              %RunError{
                reason: {:model_request_failed, %RequestError{provider: nil, reason: :busy}},
                partial: partial
              }} = result

      assert partial.output == nil
      assert partial.status == :failed
      assert partial.model.index == 1
      assert partial.run_step == 2
      assert partial.usage.input_tokens == 5
      assert partial.usage.details == %{}

      assert [%Response{usage: %{details: %{cache: %{read: 2}}}}] =
               Enum.filter(partial.messages, &is_struct(&1, Response))

      assert [%Part.ToolReturn{status: :succeeded, content: "recorded"}] = returns(partial)
      assert partial.new_messages == partial.messages
      assert is_binary(partial.run_id)
      assert_receive :effect
      refute_receive :effect
    end
  end

  test "one canonical loop advances TestModel through a tool and typed output" do
    agent =
      ExAgent.new(
        model: %TestModel{
          script: [
            {:tool_calls, [call("read")]},
            {:tool_calls, [call("final_result", %{"value" => 7})]}
          ]
        },
        tools: [tool("read", fn _ -> "ok" end)],
        output: Output,
        capabilities: [%ModelSpy{owner: self()}]
      )

    assert {:ok, sync} = ExAgent.run(agent, "go")

    assert {:result, streamed} =
             agent |> ExAgent.run_stream("go") |> Enum.to_list() |> List.last()

    for result <- [sync, streamed] do
      assert result.output == %Output{value: 7}
      assert result.model.index == 2
      assert result.run_step == 2
      assert result.status == :succeeded
      assert Enum.map(returns(result), & &1.status) == [:succeeded, :succeeded]
    end

    assert sync.usage == streamed.usage
    # The hook sees the request it answers: the model as sent, before its update.
    assert_receive {:after_model, %Response{}, 0}
    assert_receive {:after_model, %Response{}, 1}
  end

  test "fatal first batch member cannot erase a later completed effect or contributed usage" do
    owner = self()
    failed = tool("failed", fn _ -> {:error, :known_failure} end)

    effect =
      tool("effect", fn _ ->
        send(owner, :completed)
        {:ok, "ok", %Usage{input_tokens: 9, output_tokens: 3}}
      end)

    agent =
      ExAgent.new(
        model: %TestModel{
          usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 2},
          script: [{:tool_calls, [call("failed"), call("effect")]}]
        },
        tools: [failed, effect]
      )

    assert {:error, %RunError{partial: partial}} = ExAgent.run(agent, "go")
    assert_receive :completed
    assert Enum.map(returns(partial), & &1.status) == [:failed, :succeeded]
    assert partial.usage.input_tokens == 10
    assert partial.model.index == 1
  end

  test "progress updates a tool result after its hook while a sibling is still running" do
    owner = self()
    raw = String.duplicate("x", 8_192) <> "host-only-tail"

    slow =
      tool("slow", fn _ ->
        send(owner, {:slow, self()})

        receive do
          :finish -> "slow done"
        end
      end)

    fast = tool("fast", fn _ -> raw end)

    limit =
      Tool.OutputLimit.new(
        max_bytes: 256,
        keep: :head,
        tools: ["fast"],
        on_truncate: fn _ ->
          send(owner, {:shortening, self()})

          receive do
            :finish -> "see host data"
          end
        end
      )

    agent =
      ExAgent.new(
        model: %TestModel{script: [{:tool_calls, [call("slow"), call("fast")]}, "done"]},
        tools: [slow, fast],
        capabilities: [limit]
      )

    progress = fn snapshot -> send(owner, {:progress, returns(snapshot)}) end
    task = Task.async(fn -> ExAgent.run(agent, "go", on_progress: progress) end)

    assert_receive {:slow, slow_pid}, 1_000
    assert_receive {:shortening, fast_pid}, 1_000

    assert_receive {:progress,
                    [
                      %Part.ToolReturn{tool_name: "slow", status: :unknown},
                      %Part.ToolReturn{tool_name: "fast", status: :succeeded, content: ^raw}
                    ]},
                   1_000

    send(fast_pid, :finish)

    assert_receive {:progress,
                    [
                      %Part.ToolReturn{tool_name: "slow", status: :unknown},
                      %Part.ToolReturn{tool_name: "fast", status: :succeeded, content: shortened}
                    ]}
                   when byte_size(shortened) <= 256,
                   1_000

    assert shortened =~ "see host data"
    refute shortened =~ "host-only-tail"

    send(slow_pid, :finish)
    assert {:ok, %{output: "done"} = result} = Task.await(task)

    assert [
             %Part.ToolReturn{tool_name: "slow", status: :succeeded},
             %Part.ToolReturn{tool_name: "fast", status: :succeeded, content: ^shortened}
           ] = returns(result)
  end

  test "after-hook exception and timeout retain the successful effect and usage without replay" do
    for sleep? <- [false, true] do
      owner = self()

      effect =
        tool("effect", fn _ ->
          send(owner, :saved_effect)
          {:ok, "saved", %Usage{input_tokens: 3, output_tokens: 4}}
        end)

      agent =
        ExAgent.new(
          model: %TestModel{
            usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1},
            script: [{:tool_calls, [call("effect")]}, "must not run"]
          },
          tools: [effect],
          tool_timeout: 100,
          capabilities: [%AfterFailure{sleep: sleep?}]
        )

      assert {:error, %RunError{partial: partial}} = ExAgent.run(agent, "go")
      assert [%Part.ToolReturn{status: :succeeded, content: "saved"}] = returns(partial)
      assert partial.usage.input_tokens == 4
      assert partial.model.index == 1
      assert partial.usage.output_tokens == 5
      assert_receive :saved_effect
      refute_receive :saved_effect, 0
    end
  end

  test "after-tool content transformation reaches the next model without forging status or usage" do
    for mode <- [:sync, :stream] do
      {task, journal, confirmed} = start_after_rewrite(:transform, mode)
      assert {:ok, result} = Task.await(task)

      assert result.output == "receipt: 73 (reviewed)"
      assert result.status == :succeeded

      assert %Usage{input_tokens: 9, output_tokens: 4, accounting: %{"quality" => "reported"}} =
               result.usage

      assert result.request_count == 2
      assert result.model.index == 2
      assert [effective] = returns(result)
      assert effective == %{confirmed | content: %{"receipt" => 73, "reviewed" => true}}

      assert Agent.get(journal, &Enum.reverse/1) == [
               :first_request,
               {:effect, "receipt-73"},
               {:next_request, [effective]}
             ]
    end
  end

  test "invalid after-tool identity, status, usage, JSON and throw preserve the confirmed effect without replay" do
    for {invalid, cause} <- [
          forged_status: {:read_only, :status},
          forged_usage: {:read_only, :usage},
          changed_id: {:read_only, :tool_call_id},
          changed_name: {:read_only, :tool_name},
          invalid_json: :any,
          throw: {:throw, :after_tool_failed}
        ],
        mode <- [:sync, :stream] do
      {task, journal, confirmed} = start_after_rewrite(invalid, mode)

      assert {:error,
              %RunError{
                reason: {:capability_failed, AfterRewrite, :after_tool_call, reason},
                partial: partial
              }} = Task.await(task)

      if cause != :any, do: assert(reason == cause)

      assert partial.status == :failed
      assert partial.output == nil

      assert %Usage{input_tokens: 8, output_tokens: 3, accounting: %{"quality" => "reported"}} =
               partial.usage

      assert partial.request_count == 1
      assert partial.model.index == 1
      assert returns(partial) == [confirmed]
      assert Agent.get(journal, &Enum.reverse/1) == [:first_request, {:effect, "receipt-73"}]
    end
  end

  test "tool schema is prepared before model invocation and invalid args have no effect" do
    invalid = %{
      tool("effect", fn _ -> flunk("must not execute") end)
      | parameters_json_schema: %{"type" => "nonsense"}
    }

    agent = ExAgent.new(model: %Script{owner: self()}, tools: [invalid])

    assert {:error,
            %RunError{reason: {:invalid_tool_schema, "effect", [_ | _]}, partial: %{run_step: 0}}} =
             ExAgent.run(agent, "go")

    refute_receive {:request, _}

    valid = %{
      invalid
      | parameters_json_schema: %{
          "type" => "object",
          "properties" => %{"n" => %{"type" => "integer"}},
          "required" => ["n"]
        }
    }

    model = %TestModel{script: [{:tool_calls, [call("effect", %{"n" => "bad"})]}, "corrected"]}
    assert {:ok, result} = ExAgent.run(ExAgent.new(model: model, tools: [valid]), "go")
    assert [%Part.ToolReturn{status: :validation_error}] = returns(result)
  end

  test "explicitly unsupported tools reject both functions and tool output but allow sync text" do
    model = %Script{
      owner: self(),
      supports_tools: false,
      script: [response([%Part.Text{content: "text"}])]
    }

    assert {:ok, %{output: "text"}} = ExAgent.run(ExAgent.new(model: model), "go")
    assert_receive {:request, 0}

    for options <- [[tools: [tool("read", fn _ -> "ok" end)]], [output: Output]] do
      agent = ExAgent.new([model: model] ++ options)
      assert {:error, %RunError{reason: {:unsupported, :tools}}} = ExAgent.run(agent, "go")
      refute_receive {:request, _}
    end

    output_model = %Script{
      supports_tools: true,
      script: [response([call("final_result", %{"value" => 1})])]
    }

    assert {:ok, %{output: %Output{value: 1}}} =
             ExAgent.run(ExAgent.new(model: output_model, output: Output), "go")
  end

  test "hooks cannot evade effective tool permissions, argument validation or identity" do
    protected = %{
      tool("protected", fn _ -> flunk("must not execute") end)
      | parameters_json_schema: %{
          "type" => "object",
          "properties" => %{"n" => %{"type" => "integer"}}
        }
    }

    original = tool("original", fn _ -> flunk("wrong tool executed") end)
    model = %TestModel{script: [{:tool_calls, [call("protected", %{}, "fixed")]}, "done"]}
    perms = ExAgent.Permissions.new!(rules: [{"protected", :deny}])
    base = ExAgent.new(model: model, tools: [original, protected])

    assert {:ok, denied} =
             ExAgent.run(
               %{base | capabilities: [%Rewrite{args: %{"n" => 1}}]},
               "go",
               permissions: perms
             )

    assert [%Part.ToolReturn{tool_name: "protected", tool_call_id: "fixed", status: :denied}] =
             returns(denied)

    assert {:ok, invalid} =
             ExAgent.run(
               %{base | capabilities: [%Rewrite{args: %{"n" => "bad"}}]},
               "go"
             )

    assert [%Part.ToolReturn{status: :validation_error}] = returns(invalid)

    assert {:error,
            %RunError{
              reason:
                {:capability_failed, Rewrite, :before_tool_call, {:read_only, :tool_call_id}},
              partial: partial
            }} = ExAgent.run(%{base | capabilities: [%Rewrite{id: "changed"}]}, "go")

    assert [%Part.ToolReturn{status: :not_executed, tool_call_id: "fixed"}] = returns(partial)
  end

  test "missing call IDs are unique and duplicate provider IDs execute nothing" do
    safe = tool("safe", fn _ -> "ok" end)
    model = %TestModel{script: [{:tool_calls, [call("safe"), call("safe")]}, "done"]}
    assert {:ok, result} = ExAgent.run(ExAgent.new(model: model, tools: [safe]), "go")
    ids = Enum.map(returns(result), & &1.tool_call_id)
    assert length(Enum.uniq(ids)) == 2
    assert Enum.all?(ids, &is_binary/1)

    unsafe = tool("safe", fn _ -> flunk("duplicate call executed") end)

    duplicate = %TestModel{
      script: [{:tool_calls, [call("safe", %{}, "dup"), call("safe", %{}, "dup")]}]
    }

    assert {:error, %RunError{reason: :duplicate_tool_call_id, partial: partial}} =
             ExAgent.run(ExAgent.new(model: duplicate, tools: [unsafe]), "go")

    assert partial.pending_response != nil
    assert returns(partial) == []
  end

  test "model call IDs must fit in portable history in both run modes" do
    owner = self()

    write =
      tool("write", fn _ ->
        send(owner, :receipt)
        "saved"
      end)

    for {id, valid?} <- [
          {<<"receipt-", 255>>, false},
          {"注文-7", true},
          {String.duplicate("é", 256), true},
          {String.duplicate("é", 256) <> "a", false}
        ],
        execute <- [&ExAgent.run/2, &ExAgent.run_stream/2] do
      response = %Response{
        finish_reason: :tool_calls,
        parts: [call("write", %{}, id)],
        usage: %Usage{input_tokens: 1, output_tokens: 1}
      }

      model = %TestModel{script: [response, "done"]}
      agent = ExAgent.new(model: model, tools: [write])

      outcome =
        case execute.(agent, "go") do
          {_, _} = outcome -> outcome
          stream -> stream |> Enum.to_list() |> List.last()
        end

      if valid? do
        assert {tag, result} = outcome
        assert tag in [:ok, :result]
        assert [%Part.ToolReturn{tool_call_id: ^id, status: :succeeded}] = returns(result)
        assert {:ok, _} = Message.from_json(Message.to_json(result.messages))
        assert_received :receipt
      else
        assert {:error, %RunError{reason: :invalid_tool_call_id, partial: partial}} = outcome
        assert partial.request_count == 1
        assert partial.pending_response.parts == []
        assert returns(partial) == []
        refute_received :receipt
      end
    end
  end

  test "batch limits and exhausted structured validation leave paired history" do
    safe = tool("safe", fn _ -> flunk("limit must prevent effect") end)
    model = %TestModel{script: [{:tool_calls, [call("safe"), call("safe")]}]}

    agent =
      ExAgent.new(model: model, tools: [safe], usage_limits: %UsageLimits{tool_calls_limit: 1})

    assert {:error, %RunError{partial: partial}} = ExAgent.run(agent, "go")
    assert Enum.map(returns(partial), & &1.status) == [:not_executed, :not_executed]
    assert_paired(partial)

    output_model = %TestModel{
      script: [{:tool_calls, [call("final_result", %{}, "out"), call("safe", %{}, "sibling")]}]
    }

    agent = ExAgent.new(model: output_model, tools: [safe], output: Output, output_retries: 0)
    assert {:error, %RunError{partial: partial}} = ExAgent.run(agent, "go")
    assert_paired(partial)
  end

  test "truncated responses never execute their tool calls" do
    model = %TestModel{script: [%{response([call("effect")]) | finish_reason: :length}]}

    agent =
      ExAgent.new(model: model, tools: [tool("effect", fn _ -> flunk("truncated effect") end)])

    assert {:error, %RunError{reason: {:incomplete_response, :length}, partial: partial}} =
             ExAgent.run(agent, "go")

    assert returns(partial) == []
    assert [%Part.ToolCall{tool_name: "effect"}] = partial.pending_response.parts
    refute Enum.any?(partial.messages, &match?(%Response{}, &1))
  end

  test "a reused provider call ID in a later request still gets its own failure resolution" do
    model = %TestModel{
      script: [
        {:tool_calls, [call("effect", %{}, "same")]},
        {:tool_calls, [call("effect", %{}, "same")]}
      ]
    }

    agent =
      ExAgent.new(
        model: model,
        tools: [tool("effect", fn _ -> "done" end)],
        capabilities: [FailSecondResponse]
      )

    assert {:error, %RunError{partial: partial}} = ExAgent.run(agent, "go")
    assert Enum.map(returns(partial), & &1.status) == [:succeeded, :not_executed]
    assert partial.model.index == 2
    assert_paired(partial)
  end

  test "result serialization failure stops the loop as unknown without losing usage" do
    agent =
      ExAgent.new(
        model: %TestModel{
          usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1},
          script: [{:tool_calls, [call("effect")]}]
        },
        tools: [
          tool("effect", fn _ -> {:ok, self(), %Usage{input_tokens: 3, output_tokens: 2}} end)
        ]
      )

    assert {:error, %RunError{reason: {:invalid_tool_result, _, _}, partial: partial}} =
             ExAgent.run(agent, "go")

    assert [%Part.ToolReturn{status: :unknown}] = returns(partial)
    assert partial.usage.input_tokens == 4
  end

  test "context carries actual run identity, step and retry counters" do
    owner = self()

    effect =
      tool(
        "effect",
        fn ctx, _ ->
          send(owner, {:ctx, ctx})
          "ok"
        end,
        true
      )

    agent =
      ExAgent.new(
        model: %TestModel{script: [{:tool_calls, [call("effect")]}, "done"]},
        tools: [effect]
      )

    assert {:ok, result} = ExAgent.run(agent, "go")
    assert_receive {:ctx, ctx}
    assert ctx.run_id == result.run_id
    assert ctx.run_step == 1
    assert ctx.retries == %{}
    assert is_binary(ctx.tool_call_id)
  end

  test "execution exceptions never ask the model to replay an uncertain effect" do
    owner = self()

    effect =
      tool("effect", fn _ ->
        send(owner, :attempt)
        raise "uncertain"
      end)

    agent =
      ExAgent.new(
        model: %TestModel{
          script: [{:tool_calls, [call("effect")]}, {:tool_calls, [call("effect")]}]
        },
        tools: [effect]
      )

    assert {:error, %RunError{partial: partial}} = ExAgent.run(agent, "go")
    assert_receive :attempt
    refute_receive :attempt
    assert partial.model.index == 1
    assert [%Part.ToolReturn{status: :unknown}] = returns(partial)
  end

  test "run! raises the run error with its partial run" do
    agent = ExAgent.new(model: %Script{script: [{:error, :busy}]})
    exception = assert_raise RunError, fn -> ExAgent.run!(agent, "go") end

    assert %RunError{
             reason: {:model_request_failed, %ExAgent.RequestError{reason: :busy}},
             partial: %{status: :failed}
           } = exception
  end

  test "delegated failure usage is retained without copying its live model to history" do
    child_error = %RunError{
      reason: :child_failed,
      partial: %{
        usage: %Usage{input_tokens: 4, output_tokens: 2},
        model: %{private: "never-export-this"}
      }
    }

    effect = tool("delegate", fn _ -> {:error, child_error} end)

    agent =
      ExAgent.new(
        model: %TestModel{
          usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1},
          script: [{:tool_calls, [call("delegate")]}]
        },
        tools: [effect]
      )

    assert {:error, %RunError{partial: partial}} = ExAgent.run(agent, "go")
    assert partial.usage.input_tokens == 5
    refute Message.to_json(partial.messages) =~ "never-export-this"
  end

  test "Model dispatcher and public stream are lazy and release on halt" do
    source = %Source{owner: self(), events: [{:text_delta, "one"}, {:text_delta, "two"}]}
    model_stream = Model.request_stream(source, [], nil, %ExAgent.ModelRequestParameters{})
    public_stream = ExAgent.run_stream(ExAgent.new(model: source), "go")
    refute_receive {:opened, _}
    assert [{:text_delta, "one"}] = Enum.take(model_stream, 1)
    assert_receive {:closed, _}

    assert [{:text_delta, %{step: 1, text: "one"}}] =
             public_stream |> Stream.filter(&match?({:text_delta, _}, &1)) |> Enum.take(1)

    assert_receive {:closed, _}
    refute_receive {:source_event, 1}
  end

  test "suspended public enumeration makes no further progress until demand" do
    source = %Source{owner: self()}
    final = response([%Part.Text{content: "onetwo"}])
    events = [{:text_delta, "one"}, {:text_delta, "two"}, {:response, final, source}]
    stream = ExAgent.run_stream(ExAgent.new(model: %{source | events: events}), "go")

    assert {:suspended, [{:text_delta, %{text: "one"}} | _] = first, continuation} =
             Enumerable.reduce(stream, {:cont, []}, fn
               {:text_delta, %{text: "one"}} = event, acc -> {:suspend, [event | acc]}
               event, acc -> {:cont, [event | acc]}
             end)

    assert_receive {:source_event, 0}
    sup = start_supervised!(Task.Supervisor)

    for instruction <- [:cont, :halt] do
      task =
        Task.Supervisor.async_nolink(sup, fn ->
          try do
            continuation.({instruction, first})
          rescue
            error in ArgumentError -> error
          end
        end)

      assert %ArgumentError{
               message: "a suspended run stream can only be resumed or halted by its owner"
             } = Task.await(task, 1_000)
    end

    refute_receive {:source_event, 1}
    refute_received {:closed, _}

    assert {:halted, [{:result, %{output: "onetwo", status: :succeeded}} | _] = acc} =
             continuation.({:cont, first})

    assert [{:text_delta, %{text: "one"}}, {:text_delta, %{text: "two"}}] =
             acc |> Enum.reverse() |> text_and_terminal() |> Enum.drop(-1)

    assert_receive {:closed, _}
  end

  test "consumer death cancels the owned worker and cleans its adapter resource" do
    owner = self()
    source = %Source{owner: owner, events: [{:text_delta, "one"}, {:text_delta, "two"}]}

    consumer =
      spawn(fn ->
        ExAgent.run_stream(ExAgent.new(model: source), "go")
        |> Enum.each(fn
          {:text_delta, _} ->
            send(owner, :consuming)

            receive do
              :never -> :ok
            end

          _lifecycle ->
            :ok
        end)
      end)

    on_exit(fn -> ExAgent.Test.TestingAuditCore.stop_and_assert_down(consumer) end)
    assert_receive {:opened, worker}
    monitor = Process.monitor(worker)
    assert_receive :consuming
    Process.exit(consumer, :kill)
    assert_receive {:closed, ^worker}, 1_000
    assert_receive {:DOWN, ^monitor, :process, ^worker, _}, 1_000
  end

  test "stream error is one terminal and retains provisional text and cumulative usage" do
    owner = self()
    request_error = %RequestError{provider: :test, reason: :lost, status: 503}

    estimate_cost = fn usage ->
      send(owner, {:price, usage.input_tokens, usage.output_tokens})
      usage.input_tokens + usage.output_tokens
    end

    events = [
      {:usage, %Usage{input_tokens: 2, output_tokens: 1}},
      {:usage, %Usage{input_tokens: 2, output_tokens: 3}},
      {:text_delta, "partial"}
    ]

    for {terminal, reason} <- [
          {[{:error, :lost}], %RequestError{provider: nil, reason: :lost}},
          {[{:error, request_error}], request_error},
          {[], %RequestError{provider: nil, reason: :incomplete_stream}}
        ] do
      source = %Source{owner: owner, events: events ++ terminal}

      assert [
               {:text_delta, %{text: "partial"}},
               {:error, %RunError{reason: {:model_request_failed, ^reason}, partial: partial}}
             ] =
               ExAgent.new(model: source)
               |> ExAgent.run_stream("go", estimate_cost: estimate_cost)
               |> Enum.to_list()
               |> text_and_terminal()

      assert %Usage{input_tokens: 2, output_tokens: 3, accounting: accounting} = partial.usage
      assert %{"input" => "partial", "output" => "partial"} = accounting["availability"]
      assert %{"availability" => "partial", "subtotal_cents" => 5} = accounting["cost"]
      assert partial.cost_cents == nil
      assert partial.usage_status == :partial
      assert Response.text(partial.pending_response) == "partial"
      refute Enum.any?(partial.messages, &match?(%Response{}, &1))
      assert_received {:price, 2, 1}
      assert_received {:price, 2, 3}
      refute_received {:price, _, _}
    end
  end

  test "a failed stream prices usage explicitly supplied in its partial response" do
    owner = self()
    usage = %Usage{input_tokens: 3, output_tokens: 2}

    response =
      Message.new_response([%Part.Text{content: "later"}], usage: usage, finish_reason: :stop)

    error = %RequestError{provider: :test, reason: :lost, partial_response: response}

    source = %Source{
      owner: owner,
      events: [{:usage, %Usage{input_tokens: 2, output_tokens: 1}}, {:error, error}]
    }

    estimate_cost = fn usage ->
      send(owner, {:price, usage.input_tokens, usage.output_tokens})
      usage.input_tokens + usage.output_tokens
    end

    assert [{:error, %RunError{partial: partial}}] =
             ExAgent.new(model: source)
             |> ExAgent.run_stream("go", estimate_cost: estimate_cost)
             |> Enum.to_list()
             |> text_and_terminal()

    assert %Usage{input_tokens: 3, output_tokens: 2} = partial.usage
    assert partial.usage.accounting["cost"]["subtotal_cents"] == 5
    assert partial.cost_cents == nil
    assert Response.text(partial.pending_response) == "later"
    assert_received {:price, 2, 1}
    assert_received {:price, 3, 2}
    refute_received {:price, _, _}
  end

  test "direct streaming preserves failure evidence with or without a progress callback" do
    source = %Source{
      owner: self(),
      events: [
        {:thinking_delta, "first "},
        {:text_delta, "partial "},
        {:usage, %Usage{input_tokens: 2, output_tokens: 3}},
        {:thinking_delta, "thought"},
        {:text_delta, "answer"},
        {:error, :lost}
      ]
    }

    agent = ExAgent.new(model: source)

    opts = [
      stream_text: true,
      estimate_cost: fn usage -> usage.input_tokens + usage.output_tokens end
    ]

    projections =
      for progress_opts <- [[], [on_progress: fn _ -> :ok end]] do
        assert {:error,
                %RunError{
                  reason: {:model_request_failed, %RequestError{reason: :lost}},
                  partial: partial
                }} = ExAgent.run(agent, "go", opts ++ progress_opts)

        Map.take(partial, [:pending_response, :usage, :usage_status, :cost_cents, :cost_status])
      end

    assert [without_callback, with_callback] = projections
    assert without_callback == with_callback

    assert %{
             pending_response: %Response{
               parts: [
                 %Part.Text{content: "partial answer"},
                 %Part.Thinking{content: "first thought"}
               ]
             },
             usage: %Usage{
               input_tokens: 2,
               output_tokens: 3,
               accounting: %{"cost" => %{"availability" => "partial", "subtotal_cents" => 5}}
             },
             usage_status: :partial,
             cost_cents: nil,
             cost_status: :unknown
           } = without_callback
  end

  test "terminal response reconciles cumulative usage once and supplies final model" do
    final_model = %TestModel{index: 17}
    final = response([%Part.Text{content: "final"}], 5)

    source = %Source{
      owner: self(),
      events: [
        {:usage, %Usage{input_tokens: 2, output_tokens: 1}},
        {:response, final, final_model}
      ]
    }

    assert [{:result, result}] =
             ExAgent.new(model: source)
             |> ExAgent.run_stream("go")
             |> Enum.to_list()
             |> text_and_terminal()

    assert result.usage.input_tokens == 5
    assert result.model == final_model
    assert result.output == "final"
    assert result.pending_response == nil
  end

  test "EOF without terminal and legacy two-tuple response are explicit errors" do
    for events <- [[], [{:response, response([])}]] do
      source = %Source{owner: self(), events: events}

      assert [{:error, %RunError{reason: {:model_request_failed, _}}}] =
               ExAgent.new(model: source)
               |> ExAgent.run_stream("go")
               |> Enum.to_list()
               |> text_and_terminal()
    end
  end

  test "thinking deltas remain separate from text deltas and preserve the terminal response" do
    owner = self()

    final =
      response([
        %Part.Thinking{content: "thought", signature: "sig"},
        %Part.Text{content: "answer"}
      ])

    source = %Source{
      owner: owner,
      events: [
        {:thinking_delta, "thought"},
        {:text_delta, "answer"},
        {:response, final, %TestModel{index: 2}}
      ]
    }

    agent = ExAgent.new(model: source)

    elements = ExAgent.run_stream(agent, "go") |> Enum.to_list()

    assert [
             {:thinking_delta, %{step: 1, text: "thought"}},
             {:text_delta, %{step: 1, text: "answer"}},
             {:result, result}
           ] =
             Enum.filter(
               elements,
               &match?({type, _} when type in [:thinking_delta, :text_delta, :result], &1)
             )

    assert result.output == "answer"
    assert List.last(result.messages) == %{final | usage: Usage.qualify(final.usage)}
  end

  test "stream callbacks in deps are inert: deltas reach only the stream" do
    owner = self()

    observer = fn chunk ->
      send(owner, {:observed, chunk})
      raise "display failure"
    end

    agent = ExAgent.new(model: %TestModel{label: "answer"})

    assert [{:text_delta, %{text: "answer"}}, {:result, %{status: :succeeded, output: "answer"}}] =
             ExAgent.run_stream(agent, "go",
               deps: %{on_text_delta: observer, on_tool_call_delta: observer}
             )
             |> Enum.to_list()
             |> text_and_terminal()

    refute_received {:observed, _}
  end

  defmodule ToolPreviewSource do
    @behaviour ExAgent.Model
    defstruct [:owner, :final]
    def model_name(_), do: "tool-preview"
    def system(_), do: "test"
    def request(_, _, _, _), do: {:error, :stream_only}

    def request_stream(model, _, _, params) do
      send(model.owner, {:opt_in, params.tool_call_deltas})

      [
        {:tool_call_delta, %{index: 0, name: "final_result", fragment: ""}},
        {:tool_call_delta, %{index: 0, name: nil, fragment: ~s({"text":"Ho)}},
        {:tool_call_delta, %{index: 0, name: nil, fragment: ~s(la"})}},
        {:response, model.final, %TestModel{index: 2}}
      ]
    end
  end

  test "tool-argument previews reach an opted-in stream and never the result" do
    owner = self()
    final = response([%Part.Text{content: "Hola"}])
    agent = ExAgent.new(model: %ToolPreviewSource{owner: owner, final: final})

    elements = ExAgent.run_stream(agent, "go", tool_call_deltas: true) |> Enum.to_list()
    assert {:result, result} = List.last(elements)
    assert result.output == "Hola"
    assert_receive {:opt_in, true}

    assert [
             %{index: 0, tool: "unknown_tool", fragment: ""},
             %{fragment: ~s({"text":"Ho)},
             %{fragment: ~s(la"})}
           ] = for({:tool_call_delta, preview} <- elements, do: preview)

    refute Enum.any?(Message.parts(result.messages), &match?(%Part.ToolCall{}, &1))

    # Without the option the request does not opt in, and stray previews are ignored.
    elements = ExAgent.run_stream(agent, "go") |> Enum.to_list()
    assert {:result, %{output: "Hola"}} = List.last(elements)
    assert_receive {:opt_in, false}
    refute Enum.any?(elements, &match?({:tool_call_delta, _}, &1))
  end

  test "tool statuses survive JSON round trips; invalid statuses reject" do
    for status <- [:succeeded, :validation_error, :denied, :failed, :unknown, :not_executed] do
      part = %Part.ToolReturn{
        tool_name: "x",
        tool_call_id: "id",
        content: "result",
        status: status
      }

      assert {:ok, [%Message.Request{parts: [^part]}]} =
               [Message.new_request([part])] |> Message.to_json() |> Message.from_json()
    end

    assert {:error, :invalid_history} =
             Message.from_json(
               ~s([{"__type__":"request","parts":[{"__type__":"tool_return","content":null,"status":"bogus"}]}])
             )
  end

  # Text deltas and terminals of a public stream, in order.
  defp text_and_terminal(elements),
    do: Enum.filter(elements, &match?({type, _} when type in [:text_delta, :result, :error], &1))

  defp tool(name, fun, ctx? \\ false),
    do:
      Tool.new(
        name: name,
        takes_ctx: ctx?,
        parameters_json_schema: %{"type" => "object"},
        call: fun
      )

  defp start_after_rewrite(rewrite, mode) do
    owner = self()
    journal = start_supervised!({Agent, fn -> [] end}, id: make_ref())
    record = fn event -> Agent.update(journal, &[event | &1]) end

    effect =
      tool("receipt", fn _ ->
        record.({:effect, "receipt-73"})
        {:ok, %{"receipt" => 73}, %Usage{input_tokens: 7, output_tokens: 2}}
      end)

    model = %TestModel{
      usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1},
      script: [
        fn _messages, _params ->
          record.(:first_request)
          {:tool_calls, [call("receipt", %{}, "receipt-73")]}
        end,
        fn messages, _params ->
          parts = Enum.filter(Message.parts(messages), &match?(%Part.ToolReturn{}, &1))
          record.({:next_request, parts})
          [%Part.ToolReturn{content: %{"receipt" => receipt, "reviewed" => true}}] = parts
          "receipt: #{receipt} (reviewed)"
        end
      ]
    }

    agent =
      ExAgent.new(
        model: model,
        tools: [effect],
        capabilities: [%AfterRewrite{owner: owner, mode: rewrite}]
      )

    task =
      Task.async(fn ->
        opts = [on_progress: &send(owner, {:rewrite_progress, journal, &1})]

        case mode do
          :sync ->
            ExAgent.run(agent, "save", opts)

          :stream ->
            events = ExAgent.run_stream(agent, "save", opts) |> Enum.to_list()
            terminals = Enum.filter(events, &match?({type, _} when type in [:result, :error], &1))

            case terminals do
              [{:result, result}] -> {:ok, result}
              [{:error, error}] -> {:error, error}
            end
        end
      end)

    on_exit(fn -> ExAgent.Test.TestingAuditCore.stop_and_assert_down(task.pid) end)

    assert_receive {:after_tool_barrier, worker, confirmed}, 1_000

    assert confirmed == %Part.ToolReturn{
             tool_name: "receipt",
             tool_call_id: "receipt-73",
             status: :succeeded,
             content: %{"receipt" => 73},
             usage: %Usage{input_tokens: 7, output_tokens: 2}
           }

    assert Agent.get(journal, &Enum.reverse/1) == [:first_request, {:effect, "receipt-73"}]
    # The acknowledgement before after_tool makes this progress a causal barrier.
    assert_receive {:rewrite_progress, ^journal,
                    %{messages: [_request, _response, %Message.Request{parts: [^confirmed]}]}},
                   1_000

    send(worker, :continue_after_tool)
    {task, journal, confirmed}
  end

  defp call(name, args \\ %{}, id \\ nil),
    do: %Part.ToolCall{tool_name: name, args: args, tool_call_id: id}

  defp response(parts, input \\ 1),
    do: %Response{
      finish_reason:
        if(Enum.any?(parts, &is_struct(&1, ExAgent.Message.Part.ToolCall)),
          do: :tool_calls,
          else: :stop
        ),
      parts: parts,
      usage: %Usage{input_tokens: input, output_tokens: 1, details: %{cache: %{read: 2}}}
    }

  defp returns(result),
    do: Enum.filter(Message.parts(result.messages), &match?(%Part.ToolReturn{}, &1))

  defp assert_paired(result) do
    parts = Message.parts(result.messages)
    calls = for %Part.ToolCall{tool_call_id: id} <- parts, do: id

    resolved =
      for p <- parts,
          match?(%Part.ToolReturn{}, p) or match?(%Part.Retry{}, p),
          do: p.tool_call_id

    assert Enum.sort(calls) == Enum.sort(resolved)
  end
end
