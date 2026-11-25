defmodule ExAgent.OutputPreviewTest do
  use ExUnit.Case, async: false
  alias ExAgent.Message.{Part, Response}
  alias ExAgent.Event

  defmodule Child do
    use Ecto.Schema
    @primary_key false
    embedded_schema do
      field(:n, :integer)
    end

    def changeset(source, attrs),
      do:
        source
        |> Ecto.Changeset.cast(attrs, [:n])
        |> Ecto.Changeset.validate_number(:n, greater_than: 0)
  end

  defmodule Answer do
    use Ecto.Schema
    import Ecto.Changeset
    @primary_key false
    embedded_schema do
      field(:label, :string)
      embeds_one(:child, Child)
      for i <- 1..40, do: field(:"value_#{i}", :integer)
    end

    def changeset(source, attrs) do
      source
      |> cast(attrs, __schema__(:fields) -- [:child])
      |> cast_embed(:child)
      |> validate_required([:label, :child])
    end
  end

  defmodule Source do
    @behaviour ExAgent.Model
    defstruct [:deltas, :final]
    def model_name(_), do: "preview"
    def system(_), do: "test"

    def profile(_),
      do: %ExAgent.ModelProfile{supports_tools: true, supports_json_schema_output: true}

    def request(_, _, _, _), do: {:error, :stream_only}

    def request_stream(m, _, _, _) do
      finish = if is_struct(m.final, Part.ToolCall), do: :tool_calls, else: :stop
      m.deltas ++ [{:response, %Response{parts: [m.final], finish_reason: finish}, m}]
    end
  end

  defmodule Draft do
    use Ecto.Schema
    @primary_key false
    embedded_schema do
      field(:note, :string, virtual: true)
      field(:private, :string, virtual: true)
    end

    def changeset(source, attrs) do
      source |> Ecto.Changeset.cast(attrs, [:note]) |> Ecto.Changeset.validate_required([:note])
    end
  end

  defmodule Quote do
    use Ecto.Schema
    @primary_key false
    embedded_schema do
      field(:amount, :decimal)
    end
  end

  test "streaming previews suppress decimal tokens that would round to an integer" do
    schema = %{type: "object", properties: %{count: %{type: "integer"}}}

    for mode <- [:native, :prompted, :tool] do
      bytes = ~s({"count":1.0000000000000001})

      {delta, final} =
        if mode == :tool,
          do: {raw(0, "final_result", bytes), call(%{"count" => 2})},
          else: {{:text_delta, bytes}, text(~s({"count":2}))}

      model = %Source{deltas: [delta], final: final}

      events =
        ExAgent.new(model: model, output: schema, output_mode: mode)
        |> ExAgent.run_stream("count")
        |> Enum.to_list()

      assert previews(events) == []
      assert {:result, %{output: %{"count" => 2}}} = List.last(events)
    end
  end

  test "a retained argument fragment owns its budgeted bytes" do
    alias ExAgent.Run.OutputPreview
    slice = binary_part(:binary.copy("x", 2048), 80, 80)

    p =
      OutputPreview.new(%{
        on_event: self(),
        params: %{
          output_mode: :tool,
          output_tools: [
            %{
              name: "final_result",
              parameters_json_schema: ExAgent.OutputSchema.json_schema(Draft)
            }
          ]
        },
        agent: %{output: Draft},
        max_payload_bytes: 512
      })

    p = OutputPreview.tool(p, %{index: 1, name: "final_result", fragment: "{"}, %ExAgent.Run{})
    p = OutputPreview.tool(p, %{index: 1, fragment: slice}, %ExAgent.Run{})
    assert p.bytes == 81
    assert :binary.referenced_byte_size(hd(p.chunks)) == 80
  end

  test "map previews relax required in referenced schemas and preserve literal data and Event v2 redaction" do
    schema = %{
      "type" => "object",
      "required" => ["child", "tail"],
      "properties" => %{"child" => %{"$ref" => "#/$defs/child"}, "tail" => %{"type" => "integer"}},
      "$defs" => %{
        "child" => %{
          "type" => "object",
          "required" => ["complete"],
          "properties" => %{"literal" => %{"const" => %{"required" => ["data"]}}}
        }
      }
    }

    attrs = %{"child" => %{"literal" => %{"required" => ["data"]}}}
    final = put_in(Map.put(attrs, "tail", 9), ["child", "complete"], true)

    for mode <- [:native, :prompted, :tool], valid? <- [true, false] do
      bytes = if valid?, do: Jason.encode!(attrs), else: ~s({"child":{"literal":{}}})

      {delta, part} =
        if mode == :tool,
          do: {raw(0, "final_result", bytes), call(final)},
          else: {{:text_delta, bytes}, text(Jason.encode!(final))}

      agent =
        ExAgent.new(
          model: %Source{deltas: [delta], final: part},
          output: schema,
          output_mode: mode
        )

      events = Enum.to_list(ExAgent.run_stream(agent, "go"))
      assert previews(events) == if(valid?, do: [attrs], else: [])
      assert {:result, %{output: ^final}} = List.last(events)

      if valid? do
        payload = Event.payload(:output_partial, %{step: 1, output: attrs})
        assert payload.output == attrs

        assert Event.strip_content(Event.new(type: :output_partial, seq: 1, payload: payload)).payload.output ==
                 nil
      end
    end
  end

  test "an advertised virtual field can produce the only change in a draft" do
    bytes = ~s({"note":"hello","private":"unadvertised"})
    model = %Source{deltas: [{:text_delta, bytes}], final: text(bytes)}

    events =
      ExAgent.new(model: model, output: Draft, output_mode: :native)
      |> ExAgent.run_stream("go")
      |> Enum.to_list()

    assert [%Draft{note: "hello", private: nil} = draft] = previews(events)

    assert %{output: %{"note" => "hello"} = fields} =
             Event.payload(:output_partial, %{step: 1, output: draft})

    refute Map.has_key?(fields, "private")
    assert {:result, %{output: ^draft}} = List.last(events)
  end

  test "the published JSON must also fit the preview budget, including decimal expansion" do
    alias ExAgent.Run.OutputPreview
    owner = self()
    state = %ExAgent.Run{on_event: &send(owner, {:event, &1})}

    p =
      OutputPreview.new(%{
        on_event: self(),
        params: %{
          output_mode: :native,
          output_object: %{json_schema: ExAgent.OutputSchema.json_schema(Quote)}
        },
        agent: %{output: Quote},
        max_payload_bytes: 512
      })

    _ = OutputPreview.text(p, ~s({"amount":"1e600"}), state)
    refute_received {:event, _}
    _ = OutputPreview.text(p, ~s({"amount":"1e80"}), state)
    assert_received {:event, event}
    {:output_partial, data} = ExAgent.RunEvent.element(event)
    assert event.data.payload == Event.payload(:output_partial, data)
    assert byte_size(Jason.encode!(event.data.payload)) <= 512
  end

  defp raw(i, name, fragment), do: {:tool_call_delta, %{index: i, name: name, fragment: fragment}}
  defp text(json), do: %Part.Text{content: json}
  defp call(attrs), do: %Part.ToolCall{tool_call_id: "o", tool_name: "final_result", args: attrs}

  defp elements(mode, chunks, final, options \\ []) do
    model = %Source{deltas: chunks, final: final}

    ExAgent.new([model: model, output: Answer, output_mode: mode, output_retries: 0] ++ options)
    |> ExAgent.run_stream("go")
    |> Enum.to_list()
  end

  defp previews(events),
    do: for({:output_partial, %{step: 1, output: output}} <- events, do: output)

  def telemetry(_, measurements, metadata, owner),
    do: send(owner, {:preview, measurements, metadata})

  test "casts completed embedded fields before required checks, schema and host validators" do
    owner = self()
    id = make_ref()
    :ok = :telemetry.attach(id, [:exagent, :output, :partial], &__MODULE__.telemetry/4, owner)
    on_exit(fn -> :telemetry.detach(id) end)
    valid = %{"label" => "accepted", "child" => %{"n" => 2}}

    for mode <- [:tool, :native, :prompted] do
      first = ~s({"child":{"n":"-1"},"label":"incom)

      {chunks, final} =
        case mode do
          :tool ->
            {[
               raw(1, "regular", ~s({"label":"private"})),
               raw(0, "final_result", first),
               raw(1, nil, ~s(, "value_1":5})),
               raw(0, nil, ~s(plete"}))
             ], call(valid)}

          mode ->
            start = if mode == :prompted, do: "```json\n" <> first, else: first
            {[{:text_delta, start}, {:text_delta, ~s(plete"})}], text(Jason.encode!(valid))}
        end

      validator = fn value, _ ->
        send(owner, {:checked, value})
        :ok
      end

      events = elements(mode, chunks, final, output_validators: [validator])

      assert [
               %Answer{label: nil, child: %Child{n: -1}},
               %Answer{label: "incomplete", child: %Child{n: -1}}
             ] = previews(events)

      assert {:result, %{output: %Answer{label: "accepted", child: %Child{n: 2}} = accepted}} =
               List.last(events)

      assert_received {:checked, ^accepted}
      refute_received {:checked, _}
      refute Enum.any?(events, &match?({:tool_call_delta, _}, &1))
      {_, data} = Enum.find(events, &match?({:output_partial, _}, &1))
      payload = Event.payload(:output_partial, data)
      assert payload.output["child"]["n"] == -1
      event = Event.new(type: :output_partial, seq: 1, payload: payload)
      assert Event.strip_content(event).payload == %{step: 1, output: nil}

      for _ <- 1..2 do
        assert_received {:preview, measures, tags}
        assert {measures, tags} == {%{count: 1}, %{mode: mode}}
      end

      refute_received {:preview, _, _}
    end
  end

  test "only terminal validation can accept the output" do
    invalid = %{"label" => "shown", "child" => %{"n" => -1}}
    events = elements(:tool, [raw(0, "final_result", Jason.encode!(invalid))], call(invalid))
    assert [%Answer{child: %Child{n: -1}}] = previews(events)
    assert {:error, %ExAgent.RunError{}} = List.last(events)
  end

  test "suppresses oversized, untyped and duplicate-key candidates without changing the terminal" do
    valid = %{"label" => "final", "child" => %{"n" => 1}}

    for fragments <- [
          [raw(0, "regular", Jason.encode!(valid))],
          [raw(0, "final_result", ~s({"label":"aaa","label":"bbb"}))],
          [
            raw(0, "final_result", String.duplicate(" ", 65_530)),
            raw(0, nil, ~s({"label":"small"}))
          ],
          [raw(0, "final_result", Jason.encode!(%{"label" => String.duplicate("x", 65_520)}))],
          [
            raw(0, "final_result", ~s({"label":")),
            raw(0, nil, String.duplicate("x", 64_000)),
            raw(0, nil, String.duplicate("x", 2000) <> "\"}")
          ],
          [{:text_delta, Jason.encode!(valid)}]
        ] do
      events = elements(:tool, fragments, call(valid))
      assert previews(events) == []
      assert {:result, %{output: %Answer{label: "final"}}} = List.last(events)
    end

    free =
      ExAgent.new(
        model: %Source{
          deltas: [
            {:text_delta, Jason.encode!(valid)},
            raw(0, "final_result", Jason.encode!(valid))
          ],
          final: text("done")
        }
      )

    assert previews(Enum.to_list(ExAgent.run_stream(free, "go"))) == []
  end

  test "coalesces small deltas and flushes a last changed snapshot" do
    valid = %{"label" => "final", "child" => %{"n" => 1}}

    chunks =
      [raw(0, "final_result", ~s({"label":"first",))] ++
        for(i <- 1..39, do: raw(0, nil, ~s("value_#{i}":#{i},))) ++
        [raw(0, nil, ~s("value_40":40}))]

    events = elements(:tool, chunks, call(valid))
    samples = previews(events)
    assert length(samples) in 2..5
    assert List.last(samples).value_40 == 40

    assert Enum.find_index(events, &match?({:output_partial, _}, &1)) <
             Enum.find_index(events, &match?({:model_response, _}, &1))
  end

  test "a fast stream of large completed members has a hard per-request update cap" do
    valid = %{"label" => "final", "child" => %{"n" => 1}}
    padding = String.duplicate("x", 1024)

    chunks =
      for i <- 1..40 do
        prefix = if i == 1, do: "{", else: ""

        raw(
          0,
          if(i == 1, do: "final_result"),
          prefix <> ~s("value_#{i}":#{i},"padding#{i}":"#{padding}",)
        )
      end

    events = elements(:tool, chunks, call(valid))
    assert length(previews(events)) == 32
    assert {:result, %{output: %Answer{label: "final"}}} = List.last(events)
  end
end
