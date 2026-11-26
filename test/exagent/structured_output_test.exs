defmodule ExAgent.StructuredOutputTest do
  use ExUnit.Case, async: true

  alias ExAgent
  alias ExAgent.Message.Part
  alias ExAgent.Test.WeatherReport

  @valid_args ~s({"city":"Madrid","temp_c":22.0,"condition":"sunny"})
  @invalid_args ~s({"city":"Madrid","temp_c":200})

  defmodule MappedEnums do
    use Ecto.Schema
    import Ecto.Changeset
    @primary_key false
    embedded_schema do
      field(:numeric, Ecto.Enum, values: [pending: 0, done: 1])
      field(:named, Ecto.Enum, values: [pending: "P", done: "D"])
    end

    def changeset(s, a),
      do: s |> cast(a, [:numeric, :named]) |> validate_required([:numeric, :named])
  end

  test "tool unions select the schema and preserve the chosen name in history and results" do
    branches = [
      WeatherReport,
      ExAgent.Output.tool(MappedEnums, name: "enums", description: "Return enums"),
      :text
    ]

    for {name, args, mod} <- [
          {"final_result_weather_report", @valid_args, WeatherReport},
          {"enums", %{"numeric" => 1, "named" => "D"}, MappedEnums}
        ] do
      reply = {:tool_calls, [%Part.ToolCall{tool_name: name, args: args, tool_call_id: "output"}]}
      agent = ExAgent.new(model: %ExAgent.Models.Test{script: [reply]}, output: branches)

      assert {:ok,
              %ExAgent.Result{status: :succeeded, output: %^mod{}, output_name: ^name} = result} =
               ExAgent.run(agent, "choose")

      assert [%Part.ToolReturn{tool_name: ^name}] = List.last(result.messages).parts
    end

    agent = ExAgent.new(model: %ExAgent.Models.Test{script: ["reply"]}, output: branches)

    assert {:result, %ExAgent.Result{output: "reply", output_name: nil}} =
             List.last(Enum.to_list(ExAgent.run_stream(agent, "choose")))

    assert {:error, %ExAgent.RunError{partial: %ExAgent.Result{status: :failed}}} =
             ExAgent.run(
               %{agent | output: [WeatherReport, MappedEnums], output_retries: 0},
               "choose"
             )
  end

  test "invalid output inventories fail at construction" do
    model = %ExAgent.Models.Test{}

    for output <- [
          [],
          [WeatherReport, WeatherReport],
          [ExAgent.Output.tool(WeatherReport, name: "bad name"), :text]
        ] do
      assert_raise ArgumentError, fn -> ExAgent.new(model: model, output: output) end
    end

    for name <- ["final_result_extra", "chosen"] do
      assert_raise ArgumentError, fn ->
        ExAgent.new(
          model: model,
          tools: [ExAgent.Tool.new(name: name)],
          output: [ExAgent.Output.tool(WeatherReport, name: "chosen"), :text]
        )
      end
    end

    assert_raise ArgumentError, fn ->
      ExAgent.new(model: model, output: [WeatherReport, :text], output_mode: :native)
    end
  end

  defmodule EnumFollowingModel do
    @behaviour ExAgent.Model
    defstruct []

    @impl true
    def model_name(_), do: "enum-following-model"
    @impl true
    def system(_), do: "test"
    @impl true
    def profile(_),
      do: %ExAgent.ModelProfile{supports_tools: true, supports_json_schema_output: true}

    @impl true
    def request(model, _messages, _settings, params) do
      schema =
        case params.output_mode do
          :tool -> hd(params.output_tools).parameters_json_schema
          :native -> params.output_object.json_schema
        end

      data =
        Map.new(schema.properties, fn {field, definition} -> {field, hd(definition.enum)} end)

      part =
        case params.output_mode do
          :tool -> %Part.ToolCall{tool_name: "final_result", args: data}
          :native -> %Part.Text{content: Jason.encode!(data)}
        end

      {:ok,
       ExAgent.Message.new_response([part],
         finish_reason: if(params.output_mode == :tool, do: :tool_calls, else: :stop)
       ), model}
    end
  end

  defmodule NativeScript do
    @behaviour ExAgent.Model
    defstruct replies: []

    @impl true
    def model_name(_), do: "native-script"
    @impl true
    def system(_), do: "test"
    @impl true
    def profile(_),
      do: %ExAgent.ModelProfile{supports_tools: true, supports_json_schema_output: true}

    @impl true
    def request(model, messages, _settings, _params) do
      index = Enum.count(messages, &match?(%ExAgent.Message.Response{}, &1))
      reply = Enum.at(model.replies, index)

      {:ok, ExAgent.Message.new_response([%Part.Text{content: reply}], finish_reason: :stop),
       model}
    end
  end

  defmodule CitedPrice do
    use Ecto.Schema
    import Ecto.Changeset

    @primary_key false
    embedded_schema do
      field(:currency, :string)
      field(:source, Ecto.Enum, values: [quote: 10, estimate: 20], virtual: true)
      field(:local_cache, :string, virtual: true)
    end

    def changeset(price, attrs) do
      price
      |> cast(attrs, [:currency, :source])
      |> validate_required([:currency, :source])
      |> validate_inclusion(:currency, ["EUR", "USD"])
      |> validate_inclusion(:source, [:quote])
    end
  end

  test "a required virtual field publishes its type and constraints alongside persisted fields" do
    schema = ExAgent.OutputSchema.json_schema(CitedPrice)
    assert schema.required == ["currency", "source"]

    assert schema.properties == %{
             "currency" => %{type: "string", enum: ["EUR", "USD"]},
             "source" => %{type: "integer", enum: [10]}
           }

    tool = ExAgent.Tool.new(parameters_json_schema: schema)
    assert {:ok, _} = ExAgent.Tool.validate_args(tool, %{"currency" => "EUR", "source" => 10})
    assert {:error, _} = ExAgent.Tool.validate_args(tool, %{"currency" => "EUR", "source" => 20})
  end

  test "following the published schema supplies a required virtual field in one request" do
    for mode <- [:tool, :native] do
      agent = ExAgent.new(model: %EnumFollowingModel{}, output: CitedPrice, output_mode: mode)

      assert {:ok, %{request_count: 1, output: %CitedPrice{currency: "EUR", source: :quote}}} =
               ExAgent.run(agent, "Return a quoted currency")
    end
  end

  defmodule EnumLists do
    use Ecto.Schema

    @primary_key false
    embedded_schema do
      field(:states, {:array, Ecto.Enum}, values: [waiting: 0, done: 1])
      field(:roles, {:array, Ecto.Enum}, values: [:author, :editor])
    end
  end

  defmodule RaisingCode do
    use Ecto.Type
    def type, do: :string
    def cast("valid"), do: {:ok, "valid"}
    def cast(value), do: raise(ArgumentError, "unsupported code #{inspect(value)}")
    def load(value), do: {:ok, value}
    def dump(value), do: {:ok, value}
  end

  defmodule CodedOutput do
    use Ecto.Schema
    @primary_key false
    embedded_schema do
      field(:code, RaisingCode)
    end
  end

  test "enum lists advertise the storage type and allowed values for each element" do
    schema = ExAgent.OutputSchema.json_schema(EnumLists)

    assert schema.properties["states"] == %{
             type: "array",
             items: %{type: "integer", enum: [0, 1]}
           }

    assert schema.properties["roles"] == %{
             type: "array",
             items: %{type: "string", enum: ["author", "editor"]}
           }
  end

  test "the model can correct an invalid enum list using the advertised choices" do
    reply = fn state ->
      {:tool_calls,
       [
         %Part.ToolCall{
           tool_name: "final_result",
           args: %{"states" => [state], "roles" => ["author"]}
         }
       ]}
    end

    model = %ExAgent.Models.Test{
      script: [
        reply.(9),
        fn messages, params ->
          assert %Part.Retry{} = find_part(messages, Part.Retry)
          [tool] = params.output_tools
          choices = tool.parameters_json_schema.properties["states"].items.enum
          reply.(List.last(choices))
        end
      ]
    }

    agent = ExAgent.new(model: model, output: EnumLists, output_retries: 1)

    assert {:ok, %{output: %EnumLists{states: [:done], roles: [:author]}, request_count: 2}} =
             ExAgent.run(agent, "Return states and roles")
  end

  test "following mapped enum schemas succeeds in one request in tool and native modes" do
    for mode <- [:tool, :native] do
      agent =
        ExAgent.new(model: %EnumFollowingModel{}, output: MappedEnums, output_mode: mode)

      assert {:ok, %{output: %MappedEnums{numeric: :pending, named: :pending}} = result} =
               ExAgent.run(agent, "Return a status")

      assert result.request_count == 1
      refute find_part(result.messages, Part.Retry)
    end
  end

  test "the advertised schema is checked before the changeset in tool and native modes" do
    # Ecto would cast "22.0" into a float; the published schema asks for a number.
    cast_only = ~s({"city":"Madrid","temp_c":"22.0","condition":"sunny"})

    call = &{:tool_calls, [%Part.ToolCall{tool_name: "final_result", args: &1}]}

    for {mode, model} <- [
          tool: %ExAgent.Models.Test{script: [call.(cast_only), call.(@valid_args)]},
          native: %NativeScript{replies: [cast_only, @valid_args]}
        ] do
      agent = ExAgent.new(model: model, output: WeatherReport, output_mode: mode)

      assert {:ok, %{output: %WeatherReport{temp_c: 22.0}, request_count: 2} = result} =
               ExAgent.run(agent, "weather?")

      assert %Part.Retry{content: content} = find_part(result.messages, Part.Retry)
      assert content =~ ~s("path":"/temp_c")
    end
  end

  describe "structured output via the output tool" do
    test "a cast exception allows the model to correct the output" do
      reply = fn code ->
        {:tool_calls, [%Part.ToolCall{tool_name: "final_result", args: %{"code" => code}}]}
      end

      model = %ExAgent.Models.Test{
        script: [
          reply.("other"),
          fn messages, _params ->
            retry = find_part(messages, Part.Retry)

            assert %{"errors" => [%{"field" => "__changeset__", "message" => message}]} =
                     Jason.decode!(retry.content)

            refute message =~ "other"
            reply.("valid")
          end
        ]
      }

      agent = ExAgent.new(model: model, output: CodedOutput, output_retries: 1)

      assert {:ok, %{request_count: 2, output: %CodedOutput{code: "valid"}}} =
               ExAgent.run(agent, "Return a code")
    end

    test "the model can correct the exact receipt item named in a retry" do
      reply = fn items ->
        {:tool_calls, [%Part.ToolCall{tool_name: "final_result", args: %{"items" => items}}]}
      end

      items = [%{"name" => "Pen"}, %{"name" => " "}]

      model = %ExAgent.Models.Test{
        script: [
          reply.(items),
          fn messages, _params ->
            retry = find_part(messages, Part.Retry)

            assert %{
                     "errors" => [
                       %{"path" => ["items", index, "name"], "message" => "can't be blank"}
                     ]
                   } =
                     Jason.decode!(retry.content)

            reply.(List.replace_at(items, index, %{"name" => "Milk"}))
          end
        ]
      }

      agent = ExAgent.new(model: model, output: ExAgent.Test.Receipt, output_retries: 1)
      assert {:ok, %{request_count: 2, output: receipt}} = ExAgent.run(agent, "Receipt")
      assert Enum.map(receipt.items, & &1.name) == ["Pen", "Milk"]
    end

    test "valid output call → returns a validated struct" do
      model = %ExAgent.Models.Test{
        script: [
          {:tool_calls, [%Part.ToolCall{tool_name: "final_result", args: @valid_args}]}
        ]
      }

      agent = ExAgent.new(model: model, output: WeatherReport)

      assert {:ok, %{output: %WeatherReport{} = wr}} = ExAgent.run(agent, "weather?")
      assert wr.city == "Madrid"
      assert wr.temp_c == 22.0
      assert wr.condition == :sunny
    end

    test "invalid output → retry → then valid succeeds, and a Retry part is recorded" do
      model = %ExAgent.Models.Test{
        script: [
          {:tool_calls,
           [%Part.ToolCall{tool_name: "final_result", args: @invalid_args, tool_call_id: "out1"}]},
          {:tool_calls,
           [%Part.ToolCall{tool_name: "final_result", args: @valid_args, tool_call_id: "out2"}]}
        ]
      }

      agent = ExAgent.new(model: model, output: WeatherReport, output_retries: 2)

      assert {:ok, %{output: wr, messages: messages}} = ExAgent.run(agent, "weather?")

      assert wr.temp_c == 22.0

      # The first invalid attempt should have produced a tool-scoped retry so
      # provider history can be replayed without a dangling tool call.
      assert %Part.Retry{tool_name: "final_result", tool_call_id: "out1"} =
               find_part(messages, ExAgent.Message.Part.Retry)
    end

    test "invalid output that never recovers → error after retries exhausted" do
      model = %ExAgent.Models.Test{
        script: [
          {:tool_calls, [%Part.ToolCall{tool_name: "final_result", args: @invalid_args}]},
          {:tool_calls, [%Part.ToolCall{tool_name: "final_result", args: @invalid_args}]}
        ]
      }

      agent = ExAgent.new(model: model, output: WeatherReport)

      assert {:error,
              %ExAgent.RunError{
                reason: {:output_retries_exhausted, errors},
                hint: :inspect_output_schema,
                partial: %{request_count: 2}
              } = error} =
               ExAgent.run(agent, "weather?")

      assert Enum.any?(errors, &match?(%{path: "/temp_c"}, &1))
      refute Enum.any?(errors, &String.contains?(&1.message, "did not conform"))
      assert Exception.message(error) =~ "WeatherReport after 2 attempt(s)"
      assert Exception.message(error) =~ "/temp_c"
    end

    test "text response in structured mode is ignored, model asked to call the tool" do
      model = %ExAgent.Models.Test{
        script: [
          "I think the weather is fine.",
          {:tool_calls, [%Part.ToolCall{tool_name: "final_result", args: @valid_args}]}
        ]
      }

      agent = ExAgent.new(model: model, output: WeatherReport, output_retries: 3)

      assert {:ok, %{output: %WeatherReport{city: "Madrid"}}} = ExAgent.run(agent, "weather?")
    end
  end

  defp find_part(messages, mod) do
    matcher = fn
      %struct{} = part -> if struct == mod, do: part, else: nil
      _ -> nil
    end

    Enum.find_value(messages, fn
      %ExAgent.Message.Request{parts: parts} -> Enum.find_value(parts, matcher)
      %ExAgent.Message.Response{parts: parts} -> Enum.find_value(parts, matcher)
      _ -> nil
    end)
  end
end
