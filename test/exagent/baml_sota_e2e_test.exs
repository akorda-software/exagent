defmodule ExAgent.BAMLSotaE2ETest do
  use ExUnit.Case, async: true

  alias ExAgent.{Continuation, Message, Permissions, Store, TestRepo, Tool}
  alias ExAgent.Message.{Part, Response}
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.OutputSchema.Builder

  @checks_event [:exagent, :output, :checks]

  defmodule Invoice do
    use Ecto.Schema
    import Ecto.Changeset

    @primary_key false
    embedded_schema do
      field(:description, :string)
      field(:quantity, :integer)
      field(:active, :boolean)
      field(:note, :string)
      field(:category, Ecto.Enum, values: [:office, :travel])
    end

    def changeset(invoice, attrs) do
      invoice
      |> cast(attrs, [:description, :quantity, :active, :note, :category])
      |> validate_required([:quantity, :category])
    end

    def exagent_field_aliases, do: %{description: ["observacion"]}
  end

  defmodule CreditNote do
    use Ecto.Schema
    @primary_key false
    embedded_schema do
      field(:quantity, :integer)
      field(:category, Ecto.Enum, values: [:office, :travel])
    end
  end

  test "an approved compact prompted union preserves its typed result in Frame 3 on ETS" do
    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "baml-f7-e2e")
    assert_approved_union(store, :ephemeral)
  end

  @tag :postgres
  test "an approved compact prompted union preserves its typed result in Frame 3 on PostgreSQL" do
    table = "baml_e2e_#{System.unique_integer([:positive])}"
    assert :ok = Store.Postgres.migrate(TestRepo, table)
    on_exit(fn -> TestRepo.query!("DROP TABLE #{table} CASCADE") end)
    store = Store.scoped({Store.Postgres, {TestRepo, table: table}}, "baml-f7-e2e")
    assert_approved_union(store, :durable)
  end

  test "a runtime enum and description reach the request, semantic previews and final output" do
    source = %{
      type: "object",
      required: ["vendor", "summary", "category"],
      properties: %{
        vendor: %{type: "string"},
        summary: %{type: "string"},
        category: %{type: "string", enum: ["office"]}
      }
    }

    schema =
      source
      |> Builder.from_schema()
      |> Builder.add_enum_values(:category, ["hardware", "office"])
      |> Builder.put_description(:summary, "A concise line from the invoice")
      |> Builder.build!()

    first =
      "Here is the invoice.\n```json\n" <> ~s({/* response */"vendor":"shop","summary":"Paid)

    ending = ~s( in full","category":"HARDWARE",}) <> "\n```"
    response = Message.new_response([%Part.Text{content: first <> ending}], finish_reason: :stop)
    owner = self()

    request = fn messages, _params ->
      send(owner, {:model_request, messages})
      TestModel.stream([{:text_delta, first}, {:text_delta, ending}], {:finish, response})
    end

    agent =
      ExAgent.new(
        model: %TestModel{script: [request]},
        output: schema,
        output_mode: :prompted,
        output_schema_format: :compact,
        output_repair: :lenient,
        output_stream: [stream_text_fields: [:summary], not_null: [:vendor]]
      )

    assert {:ok, %{instructions: [instruction], output: %{json_schema: ^schema}}} =
             ExAgent.preview_request(agent, "read the invoice", deps: %{tenant: "demo"})

    assert instruction =~ ~s("office" | "hardware")
    assert instruction =~ "A concise line from the invoice"
    refute_received {:model_request, _}

    events = Enum.to_list(ExAgent.run_stream(agent, "read the invoice", deps: %{tenant: "demo"}))

    assert_received {:model_request,
                     [%ExAgent.Message.Request{parts: [%Part.System{content: ^instruction}, _]}]}

    assert [%{"summary" => "Paid", "vendor" => "shop"}] =
             for({:output_partial, %{output: output}} <- events, do: output)

    assert {:result,
            %{
              output: %{"vendor" => "shop", "summary" => "Paid in full", "category" => "hardware"},
              output_repair: %{repair_version: 1, kinds: kinds}
            }} = List.last(events)

    assert kinds == [
             :markdown_fence,
             :surrounding_text,
             :comments,
             :trailing_comma,
             :enum_normalization
           ]
  end

  defp assert_approved_union(store, durability) do
    owner = self()
    name = "f7-e2e-#{System.unique_integer([:positive])}"
    handler = {__MODULE__, name}
    :ok = :telemetry.attach(handler, @checks_event, &__MODULE__.checks/4, {owner, name})
    on_exit(fn -> :telemetry.detach(handler) end)

    review =
      Tool.new(
        name: "verify",
        call: fn _, %{"id" => "inv-7"} ->
          send(owner, :verified_once)
          "verified"
        end
      )

    call = %Part.ToolCall{tool_name: "verify", tool_call_id: "approval", args: %{"id" => "inv-7"}}
    description = ~s(Talleres "El Sol" SL)

    raw =
      "Extraction follows.\n```json\n" <>
        ~s({"final_result_invoice":{/* reviewed */"observacion":"#{description}","note":"first\nsecond","quantity":"7","active":" TRUE ","category":"OFFICE",}}) <>
        "\n```"

    agent =
      ExAgent.new(
        name: name,
        model: %TestModel{script: [{:tool_calls, [call]}, raw]},
        output: [Invoice, CreditNote],
        output_mode: :prompted,
        output_schema_format: :compact,
        output_repair: :lenient,
        output_checks: [
          quantity: {:pure, fn %Invoice{quantity: 7} -> :ok end},
          reference: fn %Invoice{}, _ -> {:fail, "Paper copy requested"} end
        ],
        tools: [review]
      )

    ref = %{"id" => name, "version" => "1"}

    config = %{
      id: "invoice",
      store: store,
      durability: durability,
      expires_at: nil,
      lease_ms: 60_000,
      definition: ref,
      policy: ref,
      model_ref: ref,
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }

    opts = [continuation: config, permissions: Permissions.new!(rules: [{"verify", :ask}])]

    assert {:ok, %{status: :paused, request_count: 1, run_id: run_id, output_checks: nil}} =
             ExAgent.run(agent, "extract invoice inv-7", opts)

    assert {:ok, pending} = Store.load_record(store, :agent, config.id)

    assert %{
             "frame_version" => 3,
             "cursor" => "batch",
             "run_id" => ^run_id,
             "model_data" => %{"index" => 1}
           } = get_in(pending, ~w(execution progress runtime))

    refute_received :verified_once
    refute_received {@checks_event, _, _}
    assert {:ok, [approval]} = Continuation.pending(store, config.id)

    assert {:ok, %{continuation: ready}} =
             Continuation.decide(store, approval, :approve,
               actor: :host,
               authorize: fn :host, :approve, _ -> {:ok, "reviewer"} end
             )

    assert {:ok, result} = ExAgent.resume(agent, ready, opts)

    assert %Invoice{
             description: ^description,
             note: "first\nsecond",
             quantity: 7,
             active: true,
             category: :office
           } =
             result.output

    assert result.output_name == "final_result_invoice"
    assert result.run_id == run_id
    assert result.request_count == 2

    assert result.output_repair == %{
             repair_version: 1,
             kinds: [
               :markdown_fence,
               :surrounding_text,
               :comments,
               :trailing_comma,
               :unescaped_control_chars,
               :unescaped_quotes,
               :field_alias,
               :string_to_integer,
               :string_to_boolean,
               :enum_normalization
             ]
           }

    assert result.output_checks == %{
             quantity: %{status: :passed, message: nil},
             reference: %{status: :failed, message: "Paper copy requested"}
           }

    assert_received :verified_once
    refute_received :verified_once
    assert_received {@checks_event, %{total: 2, passed: 1, failed: 1, error: 0}, meta}

    assert meta == %{
             agent: name,
             run_id: run_id,
             root_run_id: run_id,
             attempt_id: result.attempt_id,
             mode: :prompted,
             failed_checks: [:reference],
             error_checks: []
           }

    refute_received {@checks_event, _, _}

    assert [%Part.ToolReturn{tool_call_id: "approval", content: "verified", status: :succeeded}] =
             for(message <- result.messages, %Part.ToolReturn{} = part <- message.parts, do: part)

    assert Response.text(List.last(result.messages)) == raw
    assert {:ok, %{status: :completed}} = Continuation.get(store, config.id)
    assert {:ok, completed} = Store.load_record(store, :agent, config.id)

    assert %{"run_id" => ^run_id, "model_data" => %{"index" => 2}, "output_retries_used" => 0} =
             get_in(completed, ~w(execution progress runtime))

    refute Jason.encode!(completed) =~ "Paper copy requested"
  end

  def checks(event, counts, %{agent: name} = meta, {owner, name}),
    do: send(owner, {event, counts, meta})

  def checks(_, _, _, _), do: :ok
end
