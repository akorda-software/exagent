defmodule ExAgent.OutputFunctionTest do
  # K7.6b: output functions turn the validated struct into the run's output.
  use ExUnit.Case, async: false

  alias ExAgent.{Continuation, Output, Permissions, Server, Store, Tool}
  alias ExAgent.Message.{Part, Request, Response}
  alias ExAgent.Models.Test

  defmodule Total do
    use Ecto.Schema
    @primary_key false
    embedded_schema do
      field(:total, :integer)
    end

    def changeset(struct, attrs) do
      struct
      |> Ecto.Changeset.cast(attrs, [:total])
      |> Ecto.Changeset.validate_required([:total])
    end
  end

  setup do
    start_supervised!({Store.ETS, name: __MODULE__})
    %{store: Store.scoped({Store.ETS, __MODULE__}, "functions")}
  end

  defp call(name, id, total),
    do: %Part.ToolCall{tool_name: name, tool_call_id: id, args: %{"total" => total}}

  defp script(calls), do: %Test{script: Enum.map(calls, &{:tool_calls, [&1]})}

  defp returns(messages),
    do: for(%Request{parts: parts} <- messages, %Part.ToolReturn{} = r <- parts, do: r)

  defp retries(messages),
    do: for(%Request{parts: parts} <- messages, %Part.Retry{} = r <- parts, do: r)

  test "the function runs once after the validators and its value is the output" do
    owner = self()

    double = fn output, ctx ->
      send(owner, {:function, output, ctx})
      {:ok, {:booked, output.total * 2}}
    end

    # A validator replaces the struct; the function receives the replacement.
    plus_one = fn %Total{total: t} = output, _ctx -> {:ok, %{output | total: t + 1}} end

    agent =
      ExAgent.new(
        model: script([call("book", "o1", 3)]),
        output: Output.function("book", Total, double, description: "Book the total."),
        output_validators: [plus_one]
      )

    assert {:ok, %ExAgent.Result{output: {:booked, 8}, output_name: "book"} = result} =
             ExAgent.run(agent, "book it")

    assert_received {:function, %Total{total: 4}, %ExAgent.RunContext{}}
    refute_received {:function, _, _}
    assert [%Part.ToolReturn{tool_name: "book", content: "ok"}] = returns(result.messages)
    assert [%{name: "book", description: "Book the total."}] = request_tools(agent)
  end

  test "a retry sends its message back and counts toward output_retries" do
    positive = fn
      %Total{total: t}, _ when t > 0 -> {:ok, t}
      %Total{total: 0}, _ -> raise ExAgent.ModelRetry, "Not zero."
      _, _ -> {:retry, "Positive, please."}
    end

    output = [Output.function("book", Total, positive), :text]
    calls = [call("book", "o1", -1), call("book", "o2", 0), call("book", "o3", 5)]
    agent = ExAgent.new(model: script(calls), output: output, output_retries: 2)

    assert {:ok, %{output: 5, messages: messages}} = ExAgent.run(agent, "book")

    assert [
             %Part.Retry{content: "Positive, please.", tool_call_id: "o1"},
             %Part.Retry{content: "Not zero.", tool_call_id: "o2"}
           ] = retries(messages)

    agent = %{agent | output_retries: 1}

    assert {:error, %ExAgent.RunError{reason: {:output_retries_exhausted, "Not zero."}}} =
             ExAgent.run(agent, "book")
  end

  test "an error, an exception or another return fails the run with the function's name" do
    for {fun, reason} <- [
          {fn _, _ -> {:error, :sold_out} end, :sold_out},
          {fn _, _ -> raise "bug" end, {:raised, "bug"}},
          {fn _, _ -> throw(:boom) end, {:raised, "throw: :boom"}},
          {fn _, _ -> :ok end, {:invalid_result, ":ok"}},
          {fn _, _ -> {:retry, :not_text} end, {:invalid_result, "{:retry, :not_text}"}}
        ] do
      agent =
        ExAgent.new(
          model: script([call("book", "o1", 1)]),
          output: Output.function("book", Total, fun)
        )

      assert {:error,
              %ExAgent.RunError{
                reason: {:output_function_failed, "book", ^reason},
                partial: partial
              }} = ExAgent.run(agent, "book")

      assert [
               %Part.ToolReturn{
                 tool_call_id: "o1",
                 status: :failed,
                 content: "Output rejected by the output function."
               }
             ] = returns(partial.messages)
    end
  end

  test "invalid output functions fail at construction" do
    ok = fn t, _ -> {:ok, t} end

    for build <- [
          fn -> Output.function(:book, Total, ok) end,
          fn -> Output.function("book", Total, fn t -> t end) end,
          fn -> Output.function("book", Total, ok, name: "other") end,
          fn -> ExAgent.new(model: %Test{}, output: Output.function("bad name", Total, ok)) end,
          fn ->
            ExAgent.new(model: %Test{}, output: %Output{module: Total, name: "b", function: & &1})
          end,
          fn ->
            ExAgent.new(
              model: %Test{},
              tools: [Tool.new(name: "book")],
              output: Output.function("book", Total, ok)
            )
          end,
          fn ->
            ExAgent.new(
              model: %Test{},
              output: Output.function("book", Total, ok),
              output_mode: :native
            )
          end
        ] do
      assert_raise ArgumentError, build
    end
  end

  test "with a continuation the value must be exact JSON", %{store: store} do
    for {value, outcome} <- [
          {%{"booked" => 7, "items" => [1.5, nil, true]}, :ok},
          {%{booked: 7}, :error},
          {{:booked, 7}, :error},
          {%Total{total: 7}, :error}
        ] do
      fun = fn _, _ -> {:ok, value} end
      id = "json-#{System.unique_integer([:positive])}"

      agent =
        ExAgent.new(
          model: script([call("book", "o1", 7)]),
          output: Output.function("book", Total, fun)
        )

      case outcome do
        :ok ->
          assert {:ok, %{output: ^value}} =
                   ExAgent.run(agent, "book", continuation: config(store, id))

        :error ->
          assert {:error, %ExAgent.RunError{reason: {:output_not_persistable, "book"}}} =
                   ExAgent.run(agent, "book", continuation: config(store, id))

          # Without a continuation any term is the output.
          assert {:ok, %{output: ^value}} = ExAgent.run(agent, "book")
      end
    end
  end

  test "resuming swaps neither a plain output for a function nor the reverse", %{store: store} do
    owner = self()
    book = fn %Total{total: t}, _ -> {:ok, %{"booked" => t}} end

    pairs = [
      # A single output: the function forces the named descriptor.
      {Total, Output.function("final_result", Total, book), "final_result"},
      # A union: only the branch kind differs.
      {[Output.tool(Total, name: "book"), :text], [Output.function("book", Total, book), :text],
       "book"}
    ]

    for {plain, function, name} <- pairs, {from, to} <- [{plain, function}, {function, plain}] do
      id = "swap-#{System.unique_integer([:positive])}"
      build = fn output -> paused_agent(owner, output, name) end
      opts = [continuation: config(store, id), permissions: Permissions.new!(default: :ask)]

      assert {:ok, %ExAgent.Result{status: :paused, continuation: ref}} =
               ExAgent.run(build.(from), "book", opts)

      ref = approve(store, id, ref)

      assert {:error, %ExAgent.RunError{reason: :continuation_output_changed}} =
               ExAgent.resume(build.(to), ref, opts)

      assert {:ok, %ExAgent.Result{status: :succeeded, output: output, output_name: ^name}} =
               ExAgent.resume(build.(from), ref, opts)

      expected = if from == function, do: %{"booked" => 7}, else: %Total{total: 7}
      assert output == expected
    end
  end

  test "a durable Server publishes only the successful output function value and restores canonical messages",
       %{store: store} do
    owner = self()

    function = fn %Total{total: total}, _ ->
      send(owner, {:review, total})
      if total < 0, do: {:retry, "Try again"}, else: {:ok, %{"accepted" => total}}
    end

    responses =
      for {id, total} <- [{"first", -1}, {"second", 12}] do
        %Response{
          finish_reason: :tool_calls,
          parts: [
            %Part.Text{content: "private " <> id},
            call("publish", id, total)
          ]
        }
      end

    agent =
      ExAgent.new(
        model: %Test{script: responses},
        output: [Output.function("publish", Total, function), :text]
      )

    opts = [
      agent: agent,
      agent_id: "visible-function",
      namespace: store.namespace,
      store: store,
      continuation: Map.drop(config(store, "visible-function"), [:id, :store])
    ]

    {:ok, server} = Server.start_link(opts)

    assert {:ok, %{output: %{"accepted" => 12}, messages: messages}} =
             Server.chat(server, "review")

    assert_receive {:review, -1}
    assert_receive {:review, 12}

    assert for(%Response{} = r <- messages, do: Response.text(r)) == [
             "private first",
             "private second"
           ]

    assert {:ok, %{output_guarded?: true, items: rows}} =
             Server.history_page(server, projection: :visible_text)

    assert Enum.reject(rows, &is_nil/1) == ["review", ~s({"accepted":12})]
    GenServer.stop(server)

    {:ok, restored} = Server.start_link(opts)
    assert {:ok, ^messages} = Server.history(restored)
    assert {:ok, %{items: rows}} = Server.history_page(restored, projection: :visible_text)
    assert Enum.reject(rows, &is_nil/1) == ["review", ~s({"accepted":12})]
    refute_received {:review, _}
  end

  test "resume binds the map schema and representation before approving an effect", %{
    store: store
  } do
    schema = ExAgent.OutputSchema.json_schema(Total)
    {:ok, canonical} = ExAgent.Tool.JSON.normalize(schema)
    id = "schema"
    opts = [continuation: config(store, id), permissions: Permissions.new!(default: :ask)]
    build = &paused_agent(self(), &1, "final_result")

    assert {:ok, %{status: :paused, continuation: ref}} =
             ExAgent.run(build.(schema), "book", opts)

    ref = approve(store, id, ref)

    for changed <- [Map.put(canonical, "description", "changed"), Total] do
      assert {:error, %{reason: :continuation_output_changed}} =
               ExAgent.resume(build.(changed), ref, opts)

      refute_received :effect
    end

    assert {:ok, %{output: %{"total" => 7}}} = ExAgent.resume(build.(canonical), ref, opts)
    assert_received :effect
    refute_received :effect
  end

  test "a durable composition step persists the function's value", %{store: store} do
    for schema <- [Total, ExAgent.OutputSchema.json_schema(Total)],
        {value, expected} <- [
          {%{"booked" => 7}, {:ok, %{"booked" => 7}}},
          {{:booked, 7}, {:error, {:output_not_persistable, "book"}}}
        ] do
      fun = fn _, _ -> {:ok, value} end

      step = %{
        id: "A",
        agent:
          ExAgent.new(
            model: script([call("book", "o1", 7)]),
            output: Output.function("book", schema, fun)
          ),
        definition: %{id: "leaf", version: "1"},
        policy: %{id: "policy", version: "1"},
        model_ref: %{id: "model", version: "1"},
        output_ref: %{id: "output", version: "1"},
        model_codec: %{
          dump: fn m -> {:ok, %{"index" => m.index}} end,
          load: fn m, d -> {:ok, %{m | index: d["index"]}} end
        }
      }

      definition =
        ExAgent.Coordination.Composition.new(id: "sequence", version: "1", steps: [step])

      config =
        Map.drop(config(store, "composition-#{System.unique_integer([:positive])}"), [
          :definition,
          :model_ref,
          :model_codec,
          :deadline_at
        ])

      result = ExAgent.Coordination.Composition.run(definition, "initial", continuation: config)

      case expected do
        {:ok, output} ->
          assert {:ok, %{output: ^output}} = result

        {:error, reason} ->
          assert {:error, error} = result
          assert inspect(error) =~ inspect(reason)
      end
    end
  end

  defp request_tools(agent) do
    {:tool, tools, _, _} = ExAgent.Run.Output.output_config(agent)
    Enum.map(tools, &%{name: &1.name, description: &1.description})
  end

  # An effect that needs approval, then the output call under `name`.
  defp paused_agent(owner, output, name) do
    tool =
      Tool.new(
        name: "effect",
        parameters_json_schema: %{"type" => "object"},
        call: fn _, _ ->
          send(owner, :effect)
          {:ok, "saved"}
        end
      )

    model = %Test{
      script: [
        %Response{
          finish_reason: :tool_calls,
          parts: [%Part.ToolCall{tool_name: "effect", tool_call_id: "e1", args: %{}}]
        },
        {:tool_calls, [call(name, "o1", 7)]}
      ]
    }

    ExAgent.new(model: model, tools: [tool], output: output)
  end

  defp config(store, id),
    do: %{
      store: store,
      id: id,
      durability: :ephemeral,
      expires_at: nil,
      deadline_at: nil,
      lease_ms: 60_000,
      active_time_limit_ms: 30_000,
      definition: %{"id" => "fixture", "version" => "1"},
      policy: %{"id" => "policy", "version" => "1"},
      model_ref: %{"id" => "test-model", "version" => "1"},
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }

  defp approve(store, id, reference) do
    {:ok, %{record: record}} = Continuation.get(store, id, diagnostics: true)
    [{approval_id, approval}] = Map.to_list(record["execution"]["progress"]["approvals"])

    {:ok, %{record: approved}} =
      ExAgent.Test.Review.decide(store, reference.id, :approve,
        record_id: record["record_id"],
        revision: record["revision"],
        operation_id: "approve",
        approval_id: approval_id,
        payload_hash: approval["payload_hash"],
        actor: :trusted,
        authorize: fn :trusted, :approve, _ -> {:ok, "human"} end
      )

    %{reference | revision: approved["revision"]}
  end
end
