defmodule ExAgent.StructuredOutputProjectionTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Event, Retention, Server}
  alias ExAgent.Models.Test

  alias ExAgent.Test.StructuredOutputProjection.{
    DecimalOutput,
    ExpandingOutput,
    ParentOutput,
    PublicChild,
    PublicValue,
    SharedSourceOutput,
    TypedArrayOutput
  }

  @limit 2048
  @private "synthetic_private_token"

  test "terminal and history honor declared encoders inside an Ecto schema" do
    child = %PublicChild{label: "visible", token: @private}
    value = %PublicValue{label: "detail", token: @private}
    final = %ParentOutput{child: child, children: [child], details: %{"value" => value}}
    candidate = ~s({"child":{"label":"candidate"},"children":[],"details":{}})

    {event, pages} = publish(ParentOutput, candidate, final)

    expected = %{
      "public_child" => %{"label" => "visible"},
      "children" => [%{"label" => "visible"}],
      "details" => %{"value" => %{"label" => "detail"}}
    }

    assert event.payload.output == expected
    assert Enum.map(pages, &Jason.decode!/1) == [expected, expected]
    refute Jason.encode!(event) =~ @private
    assert Event.strip_content(event).payload.output == nil
  end

  test "an expanding Ecto Decimal is omitted in both terminal and history views" do
    output = %DecimalOutput{amount: Decimal.new("1E+3000")}
    assert Retention.bytes(output) < @limit
    {event, pages} = publish(DecimalOutput, ~s({"amount":1}), output)

    assert event.payload.output == %{serialization_error: true}
    assert pages == [nil, nil]
  end

  test "Ecto field sources publish only the value chosen by its embedded dump" do
    final = %SharedSourceOutput{internal_label: @private, public_label: "visible"}
    assert Ecto.embedded_dump(final, :json) == %{label: "visible"}
    candidate = ~s({"internal_label":"candidate","public_label":"candidate"})
    {event, pages} = publish(SharedSourceOutput, candidate, final)

    assert event.payload.output == %{"label" => "visible"}
    assert pages == [~s({"label":"visible"}), ~s({"label":"visible"})]
  end

  test "a declared Jason encoder has the same payload byte limit as the Ecto dump" do
    output = %ExpandingOutput{label: "x"}
    assert Retention.bytes(output) < @limit
    assert byte_size(Jason.encode!(output)) > @limit
    {event, pages} = publish(ExpandingOutput, ~s({"label":"x"}), output)

    assert event.payload.output == %{serialization_error: true}
    assert pages == [nil, nil]
  end

  test "an oversized Ecto array element stops the remaining element dumps" do
    output = %TypedArrayOutput{labels: ["first", "second"]}

    assert %{output: %{serialization_error: true}} =
             Event.result_payload(%{
               status: :succeeded,
               output: output,
               retention: %{max_payload_bytes: @limit}
             })

    assert_received {:dumped, "first"}
    refute_received {:dumped, "second"}
  end

  test "the decoded terminal value must also fit when an encoder uses compact exponents" do
    output = Jason.Fragment.new("1e1")

    assert %{output: %{serialization_error: true}} =
             Event.result_payload(%{
               status: :succeeded,
               output: output,
               retention: %{max_payload_bytes: 3}
             })
  end

  defp publish(schema, candidate, final) do
    agent =
      ExAgent.new(
        model: %Test{script: [candidate]},
        output: schema,
        output_mode: :prompted,
        output_validators: [fn _, _ -> {:ok, final} end],
        max_payload_bytes: @limit
      )

    server = start_supervised!({Server, agent: agent})
    assert {:ok, result} = Server.chat(server, "Question")
    assert result.output == final
    assert {:ok, %{items: events}} = Server.events_since(server, nil)
    assert [%Event{} = event] = Enum.filter(events, &(&1.type == :run_finished))

    pages =
      for projection <- [:visible_text, :chat] do
        assert {:ok, %{items: ["Question", projected]}} =
                 Server.history_page(server, projection: projection)

        projected
      end

    {event, pages}
  end
end
