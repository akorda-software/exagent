defmodule ExAgent.PromptedOutputTest do
  # K7: `output_mode: :prompted` asks for the JSON object in text.
  use ExUnit.Case, async: false

  alias ExAgent.{Continuation, Permissions, Store, Tool}
  alias ExAgent.Message.{Part, Request, Response}
  alias ExAgent.Models.Test

  defmodule Weather do
    use Ecto.Schema
    @primary_key false
    embedded_schema do
      field(:city, :string)
      field(:temp, :integer)
    end

    def changeset(struct, attrs) do
      struct
      |> Ecto.Changeset.cast(attrs, [:city, :temp])
      |> Ecto.Changeset.validate_required([:city])
      |> Ecto.Changeset.validate_number(:temp, less_than: 60)
      # A rule that only the changeset knows.
      |> Ecto.Changeset.validate_change(:city, fn :city, city ->
        if city == "Atlantis", do: [city: "is not a real city"], else: []
      end)
    end
  end

  # The Test script with native support, so the same agent can switch modes.
  defmodule Scripted do
    @behaviour ExAgent.Model
    defstruct script: [], index: 0

    @impl true
    def model_name(_), do: "scripted"
    @impl true
    def system(_), do: "test"
    @impl true
    def profile(_),
      do: %ExAgent.ModelProfile{supports_tools: true, supports_json_schema_output: true}

    @impl true
    def validate_resume(_, _, _, _), do: :ok

    @impl true
    def request(model, messages, settings, params) do
      test = %Test{script: model.script, index: model.index}

      with {:ok, response, next} <- Test.request(test, messages, settings, params),
           do: {:ok, response, %{model | index: next.index}}
    end
  end

  @schema ~s({"properties":{"city":{"type":"string"},"temp":{"anyOf":[{"exclusiveMaximum":60,"type":"integer"},{"type":"null"}]}},"required":["city"],"type":"object"})
  @instruction "Respond only with a JSON object that matches this JSON Schema, " <>
                 "with no text or Markdown fences before or after it:\n\n" <> @schema

  setup do
    start_supervised!({Store.ETS, name: __MODULE__})
    %{store: Store.scoped({Store.ETS, __MODULE__}, "prompted")}
  end

  # Each request's messages and parameters reach the test process.
  defp answer(text) do
    owner = self()

    fn messages, params ->
      send(owner, {:request, messages, params})
      text
    end
  end

  defp systems(messages),
    do: for(%Request{parts: parts} <- messages, %Part.System{content: c} <- parts, do: c)

  defp retries(messages),
    do: for(%Request{parts: parts} <- messages, %Part.Retry{content: c} <- parts, do: c)

  test "the model gets a text request whose instruction carries the schema" do
    for stream <- [false, true] do
      agent =
        ExAgent.new(
          model: %Test{script: [answer(~s({"city":"Paris","temp":21}))]},
          instructions: ["Be brief.", fn _ -> "Use metric units." end],
          output: Weather,
          output_mode: :prompted
        )

      assert {:ok, %ExAgent.Result{output: %Weather{city: "Paris", temp: 21}} = result} =
               ExAgent.run(agent, "weather?", stream_text: stream)

      assert_received {:request, messages, params}

      assert %{output_mode: :text, output_object: nil, output_tools: [], allow_text_output: true} =
               params

      assert systems(messages) == ["Be brief.", "Use metric units.", @instruction]
      # The instruction is the request's only: the history keeps the static part.
      assert systems(result.messages) == ["Be brief."]
    end
  end

  test "one fence around the object is accepted; other text and schema errors retry" do
    replies = [
      "Here it is: {\"city\":\"Paris\"}",
      "```json\n{\"temp\":3}\n```",
      "```json\n{\"city\":\"Atlantis\"}\n```",
      "```\n{\"city\":\"Oslo\",\"temp\":-4}\n```"
    ]

    agent =
      ExAgent.new(
        model: %Test{script: Enum.map(replies, &answer/1)},
        output: Weather,
        output_mode: :prompted,
        output_retries: 3
      )

    assert {:ok, %{output: %Weather{city: "Oslo", temp: -4}, messages: messages}} =
             ExAgent.run(agent, "weather?")

    assert [text, schema, changeset] = retries(messages)
    assert text =~ "Respond only with a JSON object"
    assert inspect(schema) =~ "city"
    assert inspect(changeset) =~ "is not a real city"

    # Every request, corrections included, carries the instruction once.
    for _ <- replies do
      assert_received {:request, request, _}
      assert Enum.count(systems(request), &(&1 == @instruction)) == 1
    end

    assert {:error, %ExAgent.RunError{reason: {:output_retries_exhausted, _}}} =
             ExAgent.run(%{agent | output_retries: 2}, "weather?")
  end

  test "prompted construction needs a single unwrapped schema" do
    for output <- [:text, [Weather, :text], ExAgent.Output.tool(Weather)] do
      assert_raise ArgumentError, fn ->
        ExAgent.new(model: %Test{}, output: output, output_mode: :prompted)
      end
    end

    assert_raise ArgumentError, ~r/:tool, :native or :prompted/, fn ->
      ExAgent.new(model: %Test{}, output: Weather, output_mode: :json)
    end
  end

  test "resuming swaps neither native nor tool output for prompted", %{store: store} do
    for {from, to} <- [{:prompted, :native}, {:native, :prompted}, {:prompted, :tool}] do
      id = "swap-#{from}-#{to}"
      opts = [continuation: config(store, id), permissions: Permissions.new!(default: :ask)]

      assert {:ok, %ExAgent.Result{status: :paused, continuation: ref}} =
               ExAgent.run(paused_agent(from), "weather?", opts)

      ref = approve(store, id, ref)

      assert {:error, %ExAgent.RunError{reason: :continuation_output_changed}} =
               ExAgent.resume(paused_agent(to), ref, opts)

      assert {:ok, %ExAgent.Result{status: :succeeded, output: %Weather{city: "Rome"}}} =
               ExAgent.resume(paused_agent(from), ref, opts)

      # The resumed request is projected again with the instruction.
      if from == :prompted do
        assert_received {:final_request, :prompted, messages}
        assert @instruction in systems(messages)
      end
    end
  end

  test "native and prompted resume bind the map schema and output representation", %{store: store} do
    schema = ExAgent.OutputSchema.json_schema(Weather)
    {:ok, canonical} = ExAgent.Tool.JSON.normalize(schema)

    for mode <- [:native, :prompted] do
      id = "map-#{mode}"
      opts = [continuation: config(store, id), permissions: Permissions.new!(default: :ask)]
      agent = %{paused_agent(mode) | output: schema}
      assert {:ok, %{status: :paused, continuation: ref}} = ExAgent.run(agent, "weather?", opts)
      ref = approve(store, id, ref)

      for other <- [Map.put(canonical, "description", "new"), Weather] do
        assert {:error, %{reason: :continuation_output_changed}} =
                 ExAgent.resume(%{agent | output: other}, ref, opts)
      end

      assert {:ok, %{status: :succeeded, output: %{"city" => "Rome"}}} =
               ExAgent.resume(%{agent | output: canonical}, ref, opts)
    end
  end

  test "durable steps admit map output tools and reject uncertifiable outputs before model IO", %{
    store: store
  } do
    schema = ExAgent.OutputSchema.json_schema(Weather)

    for {mode, output, answer, expected} <- [
          {:native, schema, ~s({"city":"Rome"}), :composition_json_output_without_tool},
          {:tool, [schema, :text], "text", :composition_json_output_without_tool},
          {:prompted, schema, ~s({"city":"Rome"}), :composition_request_projection},
          {:tool, schema,
           {:tool_calls,
            [
              %Part.ToolCall{
                tool_name: "final_result",
                tool_call_id: "answer",
                args: %{"city" => "Rome"}
              }
            ]}, :ok}
        ] do
      agent = ExAgent.new(model: %Scripted{script: [answer]}, output: output, output_mode: mode)
      result = composition(agent, store, "#{mode}-#{expected}")

      if expected == :ok do
        assert {:ok, %{output: %{"city" => "Rome"}, request_count: 1}} = result
      else
        assert {:error, %{reason: {:unsupported, ^expected}, partial: %{request_count: 0}}} =
                 result
      end
    end
  end

  test "a durable composition step refuses the request-only instruction", %{store: store} do
    agent =
      ExAgent.new(
        model: %Test{script: [~s({"city":"Rome"})]},
        output: Weather,
        output_mode: :prompted
      )

    assert {:error, error} = composition(agent, store, "composition")
    assert inspect(error) =~ ":composition_request_projection"
  end

  defmodule CanonicalHistory do
    use ExAgent.Capability
    @impl true
    def before_model_request(_, request, _), do: {:ok, %{request | messages: request.history}}
  end

  test "a prompted map leaf fails before opening the store even when a hook restores history", %{
    store: store
  } do
    for engine <- [ExAgent.Coordination.Composition, ExAgent.Coordination.Flow] do
      agent =
        ExAgent.new(
          model: %Test{script: [answer("{}")]},
          output: %{type: "object"},
          output_mode: :prompted,
          capabilities: [CanonicalHistory]
        )

      id = Atom.to_string(engine)

      assert {:error, %{reason: {:unsupported, :composition_request_projection}}} =
               composition(agent, store, id, engine)

      assert {:error, :not_found} = Store.load_record(store, :agent, id)
      refute_received {:request, _, _}
    end
  end

  test "a replaced output schema must fit the size limit on every workflow leaf", %{store: store} do
    agent = ExAgent.new(model: %Test{}, output: %{type: "object"})
    big = %{type: "object", description: String.duplicate("x", 65_536)}

    for engine <- [ExAgent.Coordination.Composition, ExAgent.Coordination.Flow],
        output <- [big, [:text, ExAgent.Output.tool(big)]] do
      assert_raise ArgumentError, ~r/65536/, fn ->
        composition(%{agent | output: output}, store, "big", engine)
      end

      assert {:error, :not_found} = Store.load_record(store, :agent, "big")
    end
  end

  defp composition(agent, store, id, engine \\ ExAgent.Coordination.Composition) do
    step = %{
      id: "A",
      agent: agent,
      definition: %{id: "leaf", version: "1"},
      policy: %{id: "policy", version: "1"},
      model_ref: %{id: "model", version: "1"},
      output_ref: %{id: "output", version: "1"},
      model_codec: %{
        dump: fn m -> {:ok, %{"index" => m.index}} end,
        load: fn m, d -> {:ok, %{m | index: d["index"]}} end
      }
    }

    kind = if engine == ExAgent.Coordination.Flow, do: :parallel, else: :sequence
    definition = engine.new(id: "sequence", version: "1", kind: kind, steps: [step])

    config =
      Map.drop(config(store, id), [:definition, :model_ref, :model_codec, :deadline_at])

    engine.run(definition, "initial", continuation: config)
  end

  # An effect that needs approval, then the final answer in `mode`.
  defp paused_agent(mode) do
    owner = self()

    tool =
      Tool.new(
        name: "effect",
        parameters_json_schema: %{"type" => "object"},
        call: fn _, _ -> {:ok, "saved"} end
      )

    final =
      case mode do
        :tool ->
          {:tool_calls,
           [
             %Part.ToolCall{
               tool_name: "final_result",
               tool_call_id: "o1",
               args: %{"city" => "Rome"}
             }
           ]}

        _ ->
          fn messages, _ ->
            send(owner, {:final_request, mode, messages})
            ~s({"city":"Rome"})
          end
      end

    model = %Scripted{
      script: [
        %Response{
          finish_reason: :tool_calls,
          parts: [%Part.ToolCall{tool_name: "effect", tool_call_id: "e1", args: %{}}]
        },
        final
      ]
    }

    ExAgent.new(model: model, tools: [tool], output: Weather, output_mode: mode)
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
      model_ref: %{"id" => "scripted", "version" => "1"},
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
