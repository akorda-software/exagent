defmodule ExAgent.OutputSchemaDescriptionsTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Continuation, OutputSchema, Store}
  alias ExAgent.Continuation.{Frame, Record}
  alias ExAgent.Message.Part
  alias ExAgent.Models.ReqLLM, as: Adapter
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.Run.Loop
  alias ExAgent.Test.MCPHTTPServer
  alias ExAgent.TestSupport.StructuredOutputCorpus.NestedOrderBenchmark

  defmodule Child do
    use Ecto.Schema
    import Ecto.Changeset

    @primary_key false
    embedded_schema do
      field(:amount, :integer)
      field(:comment, :string)
    end

    def changeset(child, attrs),
      do: child |> cast(attrs, [:amount, :comment]) |> validate_required([:amount])

    def exagent_field_descriptions do
      %{amount: "Amount in whole units", comment: "Optional line comment"}
    end
  end

  defmodule Described do
    use Ecto.Schema
    import Ecto.Changeset

    @primary_key false
    embedded_schema do
      field(:code, :string)
      field(:notes, :string)
      field(:source, :string, virtual: true)
      field(:private, :string, virtual: true)
      embeds_one(:detail, Child)
      embeds_many(:lines, Child)
    end

    def changeset(record, attrs) do
      record
      |> cast(attrs, [:code, :notes, :source])
      |> validate_required([:code, :source])
      |> cast_embed(:detail)
      |> cast_embed(:lines)
    end

    def exagent_field_descriptions do
      %{
        code: "Primary record code",
        notes: "User-provided\n  record notes",
        source: "Source label",
        detail: "Optional item detail",
        lines: "Recorded line items"
      }
    end
  end

  defmodule Configurable do
    use Ecto.Schema
    import Ecto.Changeset

    @primary_key false
    embedded_schema do
      field(:code, :string)
      field(:private, :string, virtual: true)
    end

    def changeset(row, attrs), do: row |> cast(attrs, [:code]) |> validate_required([:code])
    def exagent_field_descriptions, do: Process.get(__MODULE__)
  end

  defmodule NestedConfigurable do
    use Ecto.Schema

    @primary_key false
    embedded_schema do
      embeds_one(:detail, Configurable)
    end
  end

  @input %{
    "code" => "A",
    "notes" => "Receipt",
    "source" => "paper",
    "detail" => %{"amount" => 7, "comment" => nil},
    "lines" => [%{"amount" => 2, "comment" => "sample"}]
  }
  @envelope %{"arguments" => @input}

  test "the canonical JSON of an Ecto schema without descriptions matches 3.0.0" do
    assert {:ok, "287aa68fc1f072de9d80d57b377947b8024cf14d4af2c985f6b0a448bd818e2a"} =
             NestedOrderBenchmark |> OutputSchema.json_schema() |> Record.digest()
  end

  test "required, nullable, virtual and embedded fields place annotations at the offered property" do
    schema = Described |> OutputSchema.json_schema() |> Jason.encode!() |> Jason.decode!()
    assert_descriptions(schema)
    refute Map.has_key?(schema["properties"], "private")

    assert {:ok, %{instructions: [prompted]}} =
             ExAgent.preview_request(
               ExAgent.new(
                 model: "test",
                 output: Described,
                 output_mode: :prompted,
                 output_schema_format: :compact
               ),
               "extract"
             )

    assert prompted =~ "notes?: string | null, // User-provided record notes"
    assert prompted =~ "amount: integer, // Amount in whole units"
    refute prompted =~ "User-provided\n"
  end

  test "every boundary validates root and child descriptions before the model" do
    observer = self()
    model = %TestModel{script: [fn -> send(observer, :dispatched) end]}

    for value <- [
          [],
          %URI{},
          %{"code" => "Not an atom"},
          %{missing: "Unknown"},
          %{private: "Host-only virtual"},
          %{code: 3},
          %{code: ""},
          %{code: " \n\t "},
          %{code: <<255>>}
        ],
        output <- [Configurable, NestedConfigurable] do
      Process.put(Configurable, value)
      agent = %{ExAgent.new(model: model) | output: output}

      for validate <- [
            fn -> OutputSchema.json_schema(output) end,
            fn -> ExAgent.new(model: model, output: output) end,
            fn -> ExAgent.run(agent, "extract") end,
            fn -> ExAgent.preview_request(agent, "extract") end
          ] do
        assert_raise ArgumentError, ~r/Configurable\.exagent_field_descriptions\/0/, validate
      end
    end

    refute_received :dispatched
  end

  test "descriptions count against the encoded root schema limit" do
    Process.put(Configurable, %{code: String.duplicate("x", 65_536)})

    assert_raise ArgumentError, ~r/65536 encoded bytes/, fn ->
      OutputSchema.json_schema(NestedConfigurable)
    end

    assert_raise ArgumentError, ~r/65536 encoded bytes/, fn ->
      ExAgent.new(model: "test", output: NestedConfigurable)
    end
  end

  test "durable output descriptors bind descriptions and the output tool can complete" do
    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "descriptions")
    Process.put(Configurable, %{code: "First definition"})
    call = %Part.ToolCall{tool_name: "final_result", tool_call_id: "out", args: %{"code" => "R"}}
    agent = ExAgent.new(model: %TestModel{script: [{:tool_calls, [call]}]}, output: Configurable)
    assert {:ok, first} = Frame.output_fingerprint(Loop.parameters(agent, []))

    Process.put(Configurable, %{code: "Second definition"})
    assert {:ok, second} = Frame.output_fingerprint(Loop.parameters(agent, []))
    refute first == second

    ref = %{"id" => "descriptions", "version" => "2"}

    config = %{
      store: store,
      id: "extract",
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 30_000,
      definition: ref,
      policy: ref,
      model_ref: ref,
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, data -> {:ok, %{model | index: data["index"]}} end
      }
    }

    assert {:ok, %{status: :succeeded, output: %Configurable{code: "R"}}} =
             ExAgent.run(agent, "extract", continuation: config)

    assert {:ok, %{status: :completed}} = Continuation.get(store, "extract")
  end

  for {profile, mode} <- [
        {:responses, :tool},
        {:responses, :native},
        {:chat, :tool},
        {:chat, :native},
        {:messages, :tool},
        {:messages, :native},
        {:gemini, :tool},
        {:gemini, :prompted}
      ] do
    test "#{profile} #{mode} carries descriptions through the stock HTTP body" do
      profile = unquote(profile)
      mode = unquote(mode)
      {url, server} = peer(profile, mode)
      agent = ExAgent.new(model: model(profile, url), output: Described, output_mode: mode)

      assert {:ok, %{output: %Described{code: "A", lines: [%Child{amount: 2}]}, request_count: 1}} =
               ExAgent.run(agent, "extract")

      assert [%{method: "POST", path: path, json: body}] = MCPHTTPServer.journal(server)
      assert String.contains?(path, endpoint(profile))
      assert_descriptions(schema(profile, mode, body))
    end
  end

  test "Gemini compact projection sends sanitized descriptions in its system instruction" do
    {url, server} = peer(:gemini, :prompted)

    agent =
      ExAgent.new(
        model: model(:gemini, url),
        output: Described,
        output_mode: :prompted,
        output_schema_format: :compact
      )

    assert {:ok, %{output: %Described{}}} = ExAgent.run(agent, "extract")

    assert [%{json: %{"systemInstruction" => %{"parts" => [%{"text" => instructions}]}}}] =
             MCPHTTPServer.journal(server)

    assert instructions =~ "code: string, // Primary record code"
    assert instructions =~ "source: string, // Source label"
    assert instructions =~ "notes?: string | null, // User-provided record notes"

    assert instructions =~ """
             detail?: {
               amount: integer, // Amount in whole units
               comment?: string | null, // Optional line comment
             } | null, // Optional item detail
           """

    assert instructions =~ """
             lines?: {
               amount: integer, // Amount in whole units
               comment?: string | null, // Optional line comment
             }[], // Recorded line items
           """
  end

  defp assert_descriptions(%{"properties" => properties, "required" => required}) do
    assert Enum.sort(required) == ["code", "source"]
    assert %{"description" => "Primary record code", "type" => "string"} = properties["code"]
    assert %{"description" => "Source label", "type" => "string"} = properties["source"]

    assert %{
             "description" => "User-provided\n  record notes",
             "anyOf" => [notes, %{"type" => "null"}]
           } = properties["notes"]

    refute Map.has_key?(notes, "description")

    assert %{
             "description" => "Optional item detail",
             "anyOf" => [detail, %{"type" => "null"}]
           } = properties["detail"]

    assert %{"description" => "Recorded line items", "items" => lines} =
             properties["lines"]

    for schema <- [detail, lines] do
      assert %{"properties" => child, "required" => ["amount"]} = schema
      assert child["amount"]["description"] == "Amount in whole units"

      assert %{"description" => "Optional line comment", "anyOf" => [_, %{"type" => "null"}]} =
               child["comment"]
    end
  end

  defp peer(profile, mode) do
    reply = profile |> reply(mode) |> Jason.encode!()
    handler = fn _ -> {200, [{"content-type", "application/json"}], reply} end
    server = start_supervised!({MCPHTTPServer, owner: self(), handler: handler})
    {String.replace_suffix(MCPHTTPServer.url(server), "/mcp", ""), server}
  end

  defp model(profile, url) do
    options =
      case profile do
        :responses ->
          [model: "openai:gpt-5.5", base_url: url <> "/v1", profile: :openai_responses_v1]

        :chat ->
          [
            model: %{
              provider: :openai,
              id: "f6-chat",
              extra: %{wire: %{protocol: "openai_chat"}},
              capabilities: %{tools: %{enabled: true}, reasoning: %{enabled: false}}
            },
            base_url: url <> "/v1",
            profile: :chat_tools_v1
          ]

        :messages ->
          [model: "anthropic:claude-sonnet-4-5", base_url: url, profile: :anthropic_messages_v1]

        :gemini ->
          [model: "google:gemini-3.5-flash-lite", base_url: url <> "/v1beta", profile: :gemini_v1]
      end

    Adapter.new([api_key: "synthetic", total_timeout: 5_000] ++ options)
  end

  defp endpoint(:responses), do: "/v1/responses"
  defp endpoint(:chat), do: "/v1/chat/completions"
  defp endpoint(:messages), do: "/v1/messages"
  defp endpoint(:gemini), do: ":generateContent"

  defp schema(:responses, :tool, %{"tools" => [%{"parameters" => tool}]}),
    do: tool["properties"]["arguments"]

  defp schema(:responses, :native, body), do: body["text"]["format"]["schema"]

  defp schema(:chat, :tool, %{"tools" => [%{"function" => %{"parameters" => tool}}]}),
    do: tool["properties"]["arguments"]

  defp schema(:chat, :native, body), do: body["response_format"]["json_schema"]["schema"]

  defp schema(:messages, :tool, %{"tools" => [%{"input_schema" => tool}]}),
    do: tool["properties"]["arguments"]

  defp schema(:messages, :native, body), do: body["output_config"]["format"]["schema"]

  defp schema(:gemini, :tool, %{"tools" => [%{"functionDeclarations" => [tool]}]}),
    do: tool["parametersJsonSchema"]["properties"]["arguments"]

  defp schema(:gemini, :prompted, %{"systemInstruction" => %{"parts" => [%{"text" => text}]}}) do
    [instruction, json] = String.split(text, "\n\n", parts: 2)
    assert instruction =~ "matches this JSON Schema"
    Jason.decode!(json)
  end

  defp reply(:responses, mode) do
    output =
      case mode do
        :tool ->
          %{
            type: "function_call",
            id: "fc_f6",
            call_id: "call_f6",
            name: "final_result",
            arguments: Jason.encode!(@envelope),
            status: "completed"
          }

        :native ->
          %{
            type: "message",
            id: "msg_f6",
            role: "assistant",
            status: "completed",
            content: [%{type: "output_text", text: Jason.encode!(@input), annotations: []}]
          }
      end

    %{
      id: "resp_f6",
      object: "response",
      created_at: 1_795_000_000,
      model: "gpt-5.5",
      status: "completed",
      output: [output],
      usage: %{input_tokens: 11, output_tokens: 7, total_tokens: 18}
    }
  end

  defp reply(:chat, mode) do
    call = %{name: "final_result", arguments: Jason.encode!(@envelope)}

    {message, finish} =
      if mode == :tool,
        do:
          {%{content: nil, tool_calls: [%{id: "call_f6", type: "function", function: call}]},
           "tool_calls"},
        else: {%{content: Jason.encode!(@input)}, "stop"}

    %{
      id: "chat_f6",
      model: "f6-chat",
      choices: [%{index: 0, message: Map.put(message, :role, "assistant"), finish_reason: finish}],
      usage: %{prompt_tokens: 11, completion_tokens: 7, total_tokens: 18}
    }
  end

  defp reply(:messages, mode) do
    {content, stop} =
      if mode == :tool,
        do:
          {%{type: "tool_use", id: "toolu_f6", name: "final_result", input: @envelope},
           "tool_use"},
        else: {%{type: "text", text: Jason.encode!(@input)}, "end_turn"}

    %{
      id: "msg_f6",
      type: "message",
      role: "assistant",
      model: "claude-sonnet-4-5",
      content: [content],
      stop_reason: stop,
      usage: %{input_tokens: 11, output_tokens: 7}
    }
  end

  defp reply(:gemini, mode) do
    part =
      if mode == :tool,
        do: %{
          "functionCall" => %{name: "final_result", args: @envelope},
          "thoughtSignature" => "synthetic"
        },
        else: %{text: Jason.encode!(@input)}

    %{
      "candidates" => [
        %{"content" => %{role: "model", parts: [part]}, "index" => 0, "finishReason" => "STOP"}
      ],
      "modelVersion" => "gemini-3.5-flash-lite",
      "responseId" => "f6",
      "usageMetadata" => %{
        "promptTokenCount" => 11,
        "candidatesTokenCount" => 7,
        "totalTokenCount" => 18
      }
    }
  end
end
