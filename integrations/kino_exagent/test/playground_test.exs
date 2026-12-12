defmodule KinoExAgent.PlaygroundTest do
  use ExUnit.Case, async: true
  import Kino.Test

  alias ExAgent.Eval.Case, as: EvalCase
  alias ExAgent.{Fixture, ModelProfile, Output}
  alias ExAgent.Message.{Part, Response}
  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.OutputSchema.Builder
  alias KinoExAgent.PlaygroundSession

  @schema %{
    type: "object",
    properties: %{amount: %{type: "integer"}},
    required: ["amount"]
  }

  setup :configure_livebook_bridge

  defmodule IntermittentCompactor do
    @behaviour ExAgent.Compaction

    @impl true
    def validate(_opts) do
      checks = Process.get(__MODULE__, 0) + 1
      Process.put(__MODULE__, checks)

      # The preview succeeds and the run's validation raises once.
      if checks == 2, do: raise("compactor configuration unavailable")
      :ok
    end

    @impl true
    def compact(_, _, _), do: {:no_change}
  end

  test "a built prompted union compares formats and shows the branch and each check" do
    schema =
      @schema
      |> Builder.from_schema()
      |> Builder.put_description(:amount, "Declared subtotal")
      |> Builder.build!()

    agent =
      ExAgent.new(
        model: %TestModel{script: [~s({"bill":{"amount":7}})]},
        output: [Output.tool(schema, name: "bill"), Output.tool(@schema, name: "estimate")],
        output_mode: :prompted,
        output_checks: [
          subtotal: {:pure, fn %{"amount" => 7} -> :ok end},
          reference: {:pure, fn _ -> {:fail, "Reference unavailable"} end},
          service: fn _, _ -> raise "Check unavailable" end
        ]
      )

    %{outputs: [%{ref: form}, %{ref: preview}, %{ref: result}]} =
      agent |> KinoExAgent.playground() |> Kino.Render.to_livebook()

    submit(form, %{prompt: "extract", action: :run, output_schema_format: :compact})

    assert_output(
      %{
        type: :frame_update,
        ref: ^preview,
        update: {:replace, [%{outputs: [_, %{columns: 2, outputs: [json, compact]}]}]}
      },
      2_000
    )

    assert "JSON Schema" in texts(json)
    assert "Compact" in texts(compact)
    assert Enum.any?(texts(json), &String.contains?(&1, ~s("description":"Declared subtotal")))
    assert Enum.any?(texts(compact), &String.contains?(&1, "// Declared subtotal"))
    assert Enum.any?(texts(compact), &String.contains?(&1, "estimate: {"))

    assert_output(
      %{type: :frame_update, ref: ^result, update: {:replace, [%{type: :grid} = rendered]}},
      2_000
    )

    assert "Output branch" in texts(rendered)
    assert "bill" in texts(rendered)
    assert "Output checks" in texts(rendered)
    assert "subtotal · passed" in texts(rendered)
    assert "reference · failed\nReference unavailable" in texts(rendered)
    assert "service · error\nCheck unavailable" in texts(rendered)
  end

  test "tool unions apply the selected repair and display the selected branch" do
    call = %ToolCall{tool_name: "estimate", tool_call_id: "answer", args: %{"amount" => "7"}}

    agent =
      ExAgent.new(
        model: %TestModel{script: [{:tool_calls, [call]}]},
        output: [Output.tool(@schema, name: "bill"), Output.tool(@schema, name: "estimate")]
      )

    %{outputs: [%{ref: form}, _, %{ref: result}]} =
      agent |> KinoExAgent.playground() |> Kino.Render.to_livebook()

    submit(form, %{prompt: "estimate", action: :run, output_repair: :lenient})

    assert_output(
      %{type: :frame_update, ref: ^result, update: {:replace, [%{type: :grid} = rendered]}},
      2_000
    )

    assert "Output branch" in texts(rendered)
    assert "estimate" in texts(rendered)
    assert ~s(%{"amount" => 7}) in texts(rendered)
    assert Enum.any?(texts(rendered), &String.contains?(&1, ":string_to_integer"))
    refute "Output checks" in texts(rendered)
  end

  test "preview compares formats without dispatch, then run shows the repair and records a cassette" do
    owner = self()
    raw = ~s(Here is the amount: {"amount":"7",})
    dir = Path.join(System.tmp_dir!(), "kino-exagent-playground-#{System.os_time(:nanosecond)}")
    File.mkdir!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    model = %TestModel{
      script: [
        fn messages, _ ->
          send(owner, {:model_dispatched, messages})
          raw
        end
      ]
    }

    agent = ExAgent.new(model: model, output: @schema, output_mode: :prompted)
    path = Path.join(dir, "playground.json")

    %{outputs: [%{ref: form}, %{ref: preview}, %{ref: result}]} =
      agent |> KinoExAgent.playground(cassette_path: path) |> Kino.Render.to_livebook()

    choices = %{
      prompt: "Extract the amount",
      output_schema_format: :compact,
      output_repair: :lenient
    }

    submit(form, Map.put(choices, :action, :preview))

    assert_output(
      %{
        type: :frame_update,
        ref: ^preview,
        update:
          {:replace,
           [%{type: :grid, outputs: [savings, %{type: :grid, columns: 2} = comparison]}]}
      },
      2_000
    )

    assert savings.text =~ ~r/\d+ bytes · \d+ estimated tokens/
    assert "JSON Schema" in texts(comparison)
    assert "Compact" in texts(comparison)
    assert Enum.any?(texts(comparison), &String.contains?(&1, "double-quoted keys and strings"))
    refute_received {:model_dispatched, _}
    refute File.exists?(path)

    submit(form, Map.put(choices, :action, :run))
    assert_receive {:model_dispatched, _}, 2_000

    assert_output(
      %{type: :frame_update, ref: ^result, update: {:replace, [%{type: :grid} = rendered]}},
      2_000
    )

    rendered = texts(rendered)
    assert raw in rendered
    assert ~s(%{"amount" => 7}) in rendered
    assert Enum.any?(rendered, &String.contains?(&1, ":string_to_integer"))
    assert Enum.any?(rendered, &String.contains?(&1, "%ExAgent.Eval.Case{"))
    assert "Cassette recorded at #{path}" in rendered

    assert {:ok, fixture} = Fixture.open(path)
    agent = %{agent | output_schema_format: :compact, output_repair: :lenient}

    assert {:ok, %{output: %{"amount" => 7}}} =
             ExAgent.run(agent, choices.prompt, fixture: fixture)

    assert {:ok, %{hits: 1}} = Fixture.close(fixture)
    refute_received {:model_dispatched, _}
  end

  test "export produces a data-only case with the observed value for review" do
    agent =
      ExAgent.new(
        model: %TestModel{script: [~s({"amount":7})]},
        output: @schema,
        output_mode: :prompted
      )

    terminal = ExAgent.run(agent, "extract")

    assert {:ok,
            %EvalCase{input: "extract", expected: nil, run_opts: [], metadata: metadata} =
              exported} =
             PlaygroundSession.eval_case("example", "extract", terminal)

    assert metadata == %{source: :run, status: :succeeded, observed_output: %{"amount" => 7}}
    assert {:ok, portable} = EvalCase.to_map(exported)
    assert {:ok, ^exported} = EvalCase.from_map(portable)
  end

  test "native and tool forms offer the applicable output settings" do
    model = %TestModel{
      profile: %ExAgent.ModelProfile{supports_tools: true, supports_json_schema_output: true}
    }

    for {mode, keys} <- [
          {:tool, [:prompt, :action, :output_repair]},
          {:native, [:prompt, :action, :output_repair]},
          {:prompted, [:prompt, :action, :output_schema_format, :output_repair]}
        ] do
      agent = ExAgent.new(model: model, output: @schema, output_mode: mode)
      assert Keyword.keys(PlaygroundSession.fields(agent)) == keys
    end
  end

  test "strict controls use the model profile and the preview shows the wire schema" do
    test = self()

    call = %ToolCall{tool_name: "final_result", tool_call_id: "answer", args: %{"amount" => 7}}

    model = %TestModel{
      profile: %ModelProfile{
        supports_tools: true,
        supports_json_schema_output: true,
        strict_output_modes: [:tool, :native]
      },
      script: [
        fn _, params ->
          send(test, {:strict, params.output_strict})
          {:tool_calls, [call]}
        end
      ]
    }

    for mode <- [:tool, :native] do
      agent = ExAgent.new(model: model, output: @schema, output_mode: mode)

      assert %{attrs: %{options: [{false, "Default"}, {true, "Strict"}], default: false}} =
               PlaygroundSession.fields(agent)[:output_strict]
    end

    for agent <- [
          ExAgent.new(model: model),
          ExAgent.new(model: model, output: @schema, output_mode: :prompted)
        ] do
      refute Keyword.has_key?(PlaygroundSession.fields(agent), :output_strict)
    end

    agent = ExAgent.new(model: model, output: @schema)

    %{outputs: [%{ref: form}, %{ref: preview}, _]} =
      agent |> KinoExAgent.playground() |> Kino.Render.to_livebook()

    submit(form, %{prompt: "extract", action: :run, output_strict: true})
    assert_receive {:strict, true}, 2_000

    assert_output(
      %{type: :frame_update, ref: ^preview, update: {:replace, [rendered]}},
      2_000
    )

    assert "Strict · true" in texts(rendered)

    assert Enum.any?(texts(rendered), fn text ->
             String.starts_with?(text, "Wire schema\n") and
               String.contains?(text, ~s("additionalProperties" => false))
           end)
  end

  test "stream renders a draft and accepts a preview while waiting for the model" do
    owner = self()
    opening = ~s({"summary":"draft)
    closing = ~s( final"})

    await_release = fn ->
      send(owner, {:stream_waiting, self()})

      receive do
        :finish_stream -> :ok
      after
        5_000 -> raise "test stream was not released"
      end
    end

    events = [{:text_delta, opening}, {:await, await_release}, {:text_delta, closing}]
    terminal = %Response{finish_reason: :stop, parts: [%Part.Text{content: opening <> closing}]}

    agent =
      ExAgent.new(
        model: %TestModel{script: [TestModel.stream(events, {:finish, terminal})]},
        output: %{
          type: "object",
          properties: %{summary: %{type: "string"}},
          required: ["summary"]
        },
        output_mode: :prompted,
        output_stream: [stream_text_fields: [:summary]]
      )

    assert {:stream, "Stream"} in PlaygroundSession.fields(agent)[:action].attrs.options

    %{outputs: [%{ref: form}, %{ref: preview}, %{ref: result}]} =
      agent |> KinoExAgent.playground() |> Kino.Render.to_livebook()

    submit(form, %{prompt: "extract", action: :stream})
    assert_output(%{type: :frame_update, ref: ^preview}, 2_000)
    assert_receive {:stream_waiting, worker}, 2_000

    assert_output(
      %{
        type: :frame_update,
        ref: ^result,
        update: {:replace, [%{outputs: [%{text: "Draft output"} | _]} = draft]}
      },
      2_000
    )

    assert ~s(%{"summary" => "draft"}) in texts(draft)

    submit(form, %{prompt: "preview during streaming", action: :preview})
    assert_output(%{type: :frame_update, ref: ^preview, update: {:replace, [view]}}, 2_000)
    assert "preview during streaming" in texts(view)

    send(worker, :finish_stream)

    assert_output(
      %{
        type: :frame_update,
        ref: ^result,
        update: {:replace, [%{outputs: [%{type: :grid} | _]} = final]}
      },
      2_000
    )

    assert "Validation" in texts(final)
    assert ~s(%{"summary" => "draft final"}) in texts(final)
  end

  test "a cassette hides and rejects the stream action" do
    owner = self()

    path =
      Path.join(System.tmp_dir!(), "kino-exagent-no-stream-#{System.os_time(:nanosecond)}.json")

    model = %TestModel{
      script: [
        fn ->
          send(owner, :unexpected_model)
          "value"
        end
      ]
    }

    agent = ExAgent.new(model: model)

    assert PlaygroundSession.fields(agent, cassette_path: path)[:action].attrs.options ==
             [preview: "Preview", run: "Run"]

    %{outputs: [%{ref: form}, _, %{ref: result}]} =
      agent |> KinoExAgent.playground(cassette_path: path) |> Kino.Render.to_livebook()

    submit(form, %{prompt: "do not dispatch", action: :stream})
    assert_output(%{type: :frame_update, ref: ^result, update: {:replace, []}}, 2_000)
    refute_received :unexpected_model
    refute File.exists?(path)
  end

  test "a run with invalid output displays the raw answer and the error" do
    agent =
      ExAgent.new(
        model: %TestModel{script: ["invalid answer"]},
        output: @schema,
        output_mode: :prompted,
        output_retries: 0
      )

    %{outputs: [%{ref: form}, _, %{ref: result}]} =
      agent |> KinoExAgent.playground() |> Kino.Render.to_livebook()

    submit(form, %{prompt: "extract", action: :run})

    assert_output(
      %{type: :frame_update, ref: ^result, update: {:replace, [%{type: :grid} = rendered]}},
      2_000
    )

    rendered = texts(rendered)
    assert "invalid answer" in rendered
    assert "none" in rendered
    assert Enum.any?(rendered, &String.contains?(&1, "could not validate output"))
  end

  test "an unexpected run exception renders an error and the playground accepts another run" do
    agent =
      ExAgent.new(
        model: %TestModel{script: ["done"]},
        context_overflow: {IntermittentCompactor, []}
      )

    %{outputs: [%{ref: form}, _, %{ref: result}]} =
      agent |> KinoExAgent.playground() |> Kino.Render.to_livebook()

    submit(form, %{prompt: "first", action: :run})

    assert_output(
      %{
        type: :frame_update,
        ref: ^result,
        update: {:replace, [%{text: "Run error: compactor configuration unavailable"}]}
      },
      2_000
    )

    submit(form, %{prompt: "again", action: :run})

    assert_output(
      %{type: :frame_update, ref: ^result, update: {:replace, [%{type: :grid} = rendered]}},
      2_000
    )

    assert "done" in texts(rendered)
  end

  defp submit(ref, data) do
    send(Kino.SubscriptionManager, {:event, ref, %{origin: "test", type: :submit, data: data}})
  end

  defp texts(%{outputs: outputs}), do: Enum.flat_map(outputs, &texts/1)
  defp texts(%{text: text}), do: [text]
  defp texts(_), do: []
end
