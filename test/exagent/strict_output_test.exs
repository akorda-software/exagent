defmodule ExAgent.StrictOutputTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Model, ModelProfile, ModelRequestParameters, ModelSettings, Output, RunError}
  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.Models.{Fallback, ReqLLM}
  alias ExAgent.Models.ReqLLM.StrictSchema
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.OutputSchema.Builder
  alias ExAgent.Run.Loop
  alias ExAgent.Test.OptionalOutput

  @empty %{"type" => "object", "properties" => %{}, "required" => []}
  @text %{"type" => "string"}
  @nullable %{"anyOf" => [%{"type" => "string"}, %{"type" => "null"}]}

  defmodule OpenOutput do
    use Ecto.Schema

    @primary_key false
    embedded_schema do
      field(:metadata, :map)
    end
  end

  defmodule SwapModel do
    use ExAgent.Capability
    defstruct [:model]

    @impl true
    def before_model_request(%{model: model}, request, _ctx),
      do: {:ok, %{request | model: model}}
  end

  test "strict mode is opt-in and profiles expose only qualified modes" do
    assert ExAgent.new(model: %TestModel{}).output_strict == false
    assert Model.profile(%TestModel{}).strict_output_modes == [:tool]
    assert Model.profile(native_test()).strict_output_modes == [:native, :tool]

    for {model, modes} <- [
          {reqllm("openai:gpt-4o-mini"), [:native, :tool]},
          {chat(), [:native]},
          {reqllm("anthropic:claude-sonnet-4-5"), [:native]},
          {reqllm("openai:gpt-4o-mini", profile: :text_v1), []}
        ] do
      assert Model.profile(model).strict_output_modes == modes
    end

    implicit = %TestModel{profile: %ModelProfile{supports_tools: true}}
    assert Model.profile(implicit).strict_output_modes == []

    group = Fallback.new(models: [reqllm("openai:gpt-4o-mini"), Fallback.new(models: [chat()])])
    assert Model.profile(group).strict_output_modes == [:native]

    assert_raise ArgumentError, ~r/output_strict/, fn ->
      ExAgent.new(model: group, output: @empty, output_strict: true)
    end

    for opts <- [
          [output: :text],
          [output: @empty, output_mode: :prompted],
          [output: [@empty, :text]],
          [output: @empty, output_mode: :native, model: %TestModel{}],
          [output: @empty, model: implicit],
          [output: @empty, model: reqllm("openai:gpt-4o-mini", profile: :text_v1)]
        ] do
      assert_raise ArgumentError, ~r/output_strict/, fn ->
        ExAgent.new(Keyword.merge([model: native_test(), output_strict: true], opts))
      end
    end

    assert_raise ArgumentError, ~r/output_strict.*boolean/, fn ->
      ExAgent.new(model: %TestModel{}, output: @empty, output_strict: :yes)
    end
  end

  test "request admission fails before dispatch if capabilities replace the model" do
    owner = self()

    replacement = %TestModel{
      profile: %ModelProfile{supports_tools: true},
      script: [fn -> send(owner, :unexpected_dispatch) end]
    }

    agent =
      ExAgent.new(
        model: %TestModel{},
        output: @empty,
        output_strict: true,
        capabilities: [%SwapModel{model: replacement}]
      )

    params = Loop.parameters(agent, [])
    supported = Model.profile(agent.model)
    assert :ok = ModelProfile.check_request(supported, [], params)

    for changes <- [
          %{allow_text_output: true},
          %{output_tools: []},
          %{output_mode: :text},
          %{output_mode: :prompted}
        ] do
      assert {:error, {:unsupported, :strict_output}} =
               ModelProfile.check_request(supported, [], Map.merge(params, changes))
    end

    assert {:error,
            %RunError{reason: {:unsupported, :strict_output}, partial: %{request_count: 0}}} =
             ExAgent.run(agent, "go")

    refute_received :unexpected_dispatch
  end

  test "Ecto projection closes every object, preserves nullable embeds and requires embeds_many" do
    agent = ExAgent.new(model: native_test(), output: OptionalOutput, output_mode: :native)

    assert {:ok, %{output: %{strict: false, wire_schema: nil, json_schema: raw}}} =
             ExAgent.preview_request(agent, "go")

    assert {:ok, %{output: %{strict: true, wire_schema: wire, json_schema: ^raw}}} =
             ExAgent.preview_request(%{agent | output_strict: true}, "go", deps: :unused)

    assert wire["required"] == ~w(detail items note score status tags)
    assert wire["additionalProperties"] == false

    assert [%{"type" => "string", "enum" => ["short", "long"]}, %{"type" => "null"}] =
             wire["properties"]["note"]["anyOf"]

    assert [embedded, %{"type" => "null"}] = wire["properties"]["detail"]["anyOf"]
    assert embedded == wire["properties"]["items"]["items"]
    assert embedded["required"] == ~w(name quantity unit_price)
    assert embedded["additionalProperties"] == false

    call = %ToolCall{
      tool_name: "final_result",
      tool_call_id: "output",
      args: %{"note" => nil, "detail" => %{"name" => "sample", "quantity" => nil}, "items" => []}
    }

    agent =
      ExAgent.new(
        model: %TestModel{script: [{:tool_calls, [call]}]},
        output: OptionalOutput,
        output_strict: true
      )

    assert {:ok, %{output: %{wire_schema: %{"final_result" => tool}}}} =
             ExAgent.preview_request(agent, "go")

    assert tool["properties"]["arguments"] == wire

    assert {:ok, %{output: %OptionalOutput{note: nil, items: [], detail: detail}}} =
             ExAgent.run(agent, "go")

    assert %{name: "sample", quantity: nil} = detail

    assert_raise ArgumentError, ~r{/metadata.*additionalProperties}, fn ->
      ExAgent.new(model: %TestModel{}, output: OpenOutput, output_strict: true)
    end
  end

  test "a Builder schema keeps its local constraint and the final map keeps null" do
    schema =
      Builder.new()
      |> Builder.put_field(:name, :string, required: true)
      |> Builder.put_field(:nickname, :string, min_length: 3, description: "A short name")
      |> Builder.build!()

    owner = self()
    first = ~s({"name":"Ada","nickname":"x"})
    second = ~s({"name":"Ada","nickname":null})

    model =
      native_test([
        fn _, params ->
          send(owner, {:local_schema, params.output_strict, params.output_object.json_schema})
          first
        end,
        second
      ])

    agent =
      ExAgent.new(model: model, output: schema, output_mode: :native, output_strict: true)

    assert {:ok, %{output: %{wire_schema: wire, json_schema: ^schema}}} =
             ExAgent.preview_request(agent, "go")

    assert wire["required"] == ["name", "nickname"]
    assert wire["additionalProperties"] == false

    assert wire["properties"]["nickname"] == %{
             "anyOf" => @nullable["anyOf"],
             "description" => "A short name"
           }

    assert {:ok, %{output: %{"name" => "Ada", "nickname" => nil}, request_count: 2}} =
             ExAgent.run(agent, "go")

    assert_received {:local_schema, true, ^schema}
  end

  test "handwritten nullable types are admitted and errors point to the unsupported field" do
    nullable_type = %{"type" => ["string", "null"]}
    nullable_object = %{"type" => ["object", "null"], "properties" => %{}}
    schema = object(%{"note" => nullable_type, "child" => nullable_object}, [])
    assert %{"properties" => %{"note" => ^nullable_type, "child" => child}} = native_wire(schema)
    assert %{"anyOf" => [%{"additionalProperties" => false}, %{"type" => "null"}]} = child

    for {property, expected} <- [
          {@text, ~r{/bad~1key: optional properties}},
          {Map.put(nullable_type, "not", %{"type" => "null"}),
           ~r{/bad~1key: optional properties}},
          {Map.put(@empty, "additionalProperties", true), ~r{/bad~1key: additionalProperties}},
          {Map.put(@empty, "additionalProperties", @text), ~r{/bad~1key: additionalProperties}},
          {%{"oneOf" => [@text, %{"type" => "integer"}]}, ~r{/bad~1key: oneOf}},
          {%{"allOf" => [@text]}, ~r{/bad~1key: allOf}},
          {Map.put(@empty, "patternProperties", %{"^x" => @text}),
           ~r{/bad~1key: patternProperties}},
          {%{"type" => "array", "prefixItems" => [@text]}, ~r{/bad~1key: prefixItems}},
          {%{"$ref" => "#/$defs/value"}, ~r{/bad~1key: \$ref}},
          {Map.put(nullable_type, "not", %{"$ref" => "#/$defs/value"}), ~r{/bad~1key/not: \$ref}}
        ] do
      schema = Map.put(object(%{"bad/key" => property}, []), "$defs", %{"value" => @text})
      assert_raise ArgumentError, expected, fn -> native_wire(schema) end
    end

    tuple = %{"type" => "array", "items" => [@text, %{"type" => "integer"}]}

    draft7 =
      object(%{"pair" => tuple}, ["pair"])
      |> Map.put("$schema", "http://json-schema.org/draft-07/schema#")

    assert_raise ArgumentError, ~r{/pair: tuple items}, fn -> native_wire(draft7) end
  end

  test "strict projection rejects implicit free objects and accepts explicit empty objects" do
    open = %{"type" => "object"}
    rows = %{"type" => "array", "items" => open}

    for {model, mode} <- [
          {reqllm("openai:gpt-4o-mini"), :native},
          {reqllm("openai:gpt-4o-mini"), :tool},
          {chat(), :native},
          {native_test(), :native},
          {native_test(), :tool}
        ] do
      opts = [model: model, output_mode: mode, output_strict: true]

      for {schema, path} <- [
            {open, "/"},
            {object(%{"meta" => open}, ["meta"]), "/meta"},
            {object(%{"rows" => rows}, ["rows"]), "/rows/items"}
          ] do
        {output, location} =
          if mode == :tool,
            do:
              {[Output.tool(schema, name: "report"), Output.tool(@empty, name: "other")],
               "report #{path}"},
            else: {schema, path}

        error = assert_raise ArgumentError, fn -> ExAgent.new([output: output] ++ opts) end
        assert error.message =~ "#{location}: object must declare properties"
      end

      for empty <- [Builder.build!(Builder.new()), Map.put(open, "additionalProperties", false)] do
        agent = ExAgent.new([output: empty] ++ opts)

        assert {:ok, %{output: %{strict: true, wire_schema: schema}}} =
                 ExAgent.preview_request(agent, "go")

        actual =
          case mode do
            :native -> schema
            :tool -> schema["final_result"]["properties"]["arguments"]
          end

        assert actual == Map.put(@empty, "additionalProperties", false)
      end
    end
  end

  test "depth and budgets are checked on the complete wire including the mandatory envelope" do
    nested =
      Enum.reduce(1..10, @text, fn _, field -> object(%{"nested" => field}, ["nested"]) end)

    assert is_map(native_wire(nested))

    assert_raise ArgumentError, ~r{/nested/nested.*depth_limit}, fn ->
      native_wire(object(%{"nested" => nested}, ["nested"]))
    end

    assert_raise ArgumentError, ~r{/arguments/nested.*depth_limit}, fn ->
      ExAgent.new(model: %TestModel{}, output: nested, output_strict: true)
    end

    properties = Map.new(1..5_001, &{Integer.to_string(&1), @text})
    too_many_properties = object(properties, Map.keys(properties))

    for {schema, budget} <- [
          {too_many_properties, "properties"},
          {object(%{"choice" => %{"type" => "integer", "enum" => Enum.to_list(1..1_001)}}, [
             "choice"
           ]), "enums"},
          {object(%{"choice" => %{"enum" => [String.duplicate("π", 120_001)]}}, ["choice"]),
           "characters"}
        ] do
      params = %ModelRequestParameters{
        output_mode: :native,
        output_object: %{json_schema: schema, module: nil}
      }

      assert {:error, detail} = StrictSchema.openai(params)
      assert detail =~ "{:schema_budget, :#{budget}}"
    end
  end

  test "a mixed fallback validates every leaf and reports their native wire schemas in order" do
    openai = reqllm("openai:gpt-4o-mini")
    anthropic = reqllm("anthropic:claude-sonnet-4-5")
    fallback = Fallback.new(models: [openai, Fallback.new(models: [anthropic])])
    assert Model.profile(fallback).strict_output_modes == [:native]

    schema = object(%{"note" => @nullable}, [])

    agent =
      ExAgent.new(model: fallback, output: schema, output_strict: true, output_mode: :native)

    assert {:ok, %{output: %{wire_schema: [openai_schema, anthropic_schema]}}} =
             ExAgent.preview_request(agent, "go")

    assert openai_schema["required"] == ["note"]
    assert anthropic_schema["required"] == []

    optional = Map.new(1..25, &{Integer.to_string(&1), @nullable})
    too_many_optional = object(optional, [])
    unions = Map.take(optional, Enum.map(1..17, &Integer.to_string/1))

    for {schema, reason} <- [
          {too_many_optional, ~r/Anthropic.*optional properties/},
          {object(unions, Map.keys(unions)), ~r/Anthropic.*union types/},
          {object(%{"note" => @text}, []), ~r{/note: optional properties}}
        ] do
      assert_raise ArgumentError, reason, fn ->
        ExAgent.new(model: fallback, output: schema, output_strict: true, output_mode: :native)
      end
    end

    agent =
      ExAgent.new(
        model: openai,
        output: too_many_optional,
        output_strict: true,
        output_mode: :native,
        capabilities: [%SwapModel{model: fallback}]
      )

    params = Loop.parameters(agent, [])

    assert {:error, %{reason: {:unsupported, :strict_output}}} =
             Fallback.request(fallback, [], %ModelSettings{}, params)

    assert {:error, %{reason: {:unsupported, :strict_output}}} =
             ReqLLM.validate_resume(anthropic, [], %ModelSettings{}, params)

    assert {:error,
            %RunError{reason: {:unsupported, :strict_output}, partial: %{request_count: 0}}} =
             ExAgent.run(agent, "go")
  end

  defp object(properties, required),
    do: %{@empty | "properties" => properties, "required" => required}

  defp native_wire(schema) do
    agent =
      ExAgent.new(model: native_test(), output: schema, output_strict: true, output_mode: :native)

    assert {:ok, %{output: %{wire_schema: wire}}} = ExAgent.preview_request(agent, "go")
    wire
  end

  defp native_test(script \\ []) do
    profile = Model.profile(%TestModel{})

    %TestModel{
      profile: %{
        profile
        | supports_json_schema_output: true,
          strict_output_modes: [:native, :tool]
      },
      script: script
    }
  end

  defp chat do
    reqllm(%{
      provider: :openai,
      id: "strict-output-chat",
      extra: %{wire: %{protocol: "openai_chat"}},
      capabilities: %{tools: %{enabled: true}, reasoning: %{enabled: false}}
    })
  end

  defp reqllm(model, opts \\ []),
    do:
      ReqLLM.new([model: model, api_key: "synthetic", base_url: "http://127.0.0.1:1/v1"] ++ opts)
end
