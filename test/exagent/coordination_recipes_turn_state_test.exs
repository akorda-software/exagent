defmodule ExAgent.CoordinationRecipesTurnStateTest do
  # Recipe "Derive tool-written state from confirmed tool returns" (D6): no
  # public run state. The state is a pure fold over the history, and a
  # capability narrows the next request's tools with before_model_request.
  use ExUnit.Case, async: true

  alias ExAgent.Message.Part
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.Tool

  defmodule Cart do
    alias ExAgent.Message.Part

    # Only a :succeeded return confirms the effect. The SKU comes from the
    # call's arguments, so withheld or omitted content does not matter.
    def from_messages(messages) do
      parts = Enum.flat_map(messages, & &1.parts)

      calls =
        for %Part.ToolCall{tool_name: "add_item", tool_call_id: id, args: args} <- parts,
            into: %{},
            do: {id, args["sku"]}

      for %Part.ToolReturn{tool_name: "add_item", status: :succeeded, tool_call_id: id} <- parts,
          Map.has_key?(calls, id),
          do: calls[id]
    end
  end

  defmodule CheckoutGate do
    use ExAgent.Capability
    defstruct []

    # Offer checkout only once the confirmed history holds an item.
    @impl true
    def before_model_request(_cap, request, _ctx) do
      case Cart.from_messages(request.history) do
        [] -> {:ok, %{request | tools: Enum.reject(request.tools, &(&1.name == "checkout"))}}
        _items -> {:ok, request}
      end
    end
  end

  defp tools do
    add =
      Tool.new(
        name: "add_item",
        description: "Add an item by SKU",
        parameters_json_schema: %{type: "object", properties: %{sku: %{type: "string"}}},
        takes_ctx: false,
        call: fn
          %{"sku" => "sku-" <> _ = sku} -> {:ok, "added #{sku}"}
          %{"sku" => _} -> {:tool_error, "unknown SKU"}
        end
      )

    checkout =
      Tool.new(
        name: "checkout",
        description: "Check out the cart",
        parameters_json_schema: %{type: "object"},
        takes_ctx: false,
        call: fn _ -> {:ok, "ordered"} end
      )

    [add, checkout]
  end

  defp call(name, id, args), do: %Part.ToolCall{tool_name: name, tool_call_id: id, args: args}

  defp offered(parent, reply) do
    fn _messages, params ->
      send(parent, {:offered, params.function_tools |> Enum.map(& &1.name) |> Enum.sort()})
      reply
    end
  end

  test "the fold counts only confirmed returns" do
    messages = [
      %ExAgent.Message.Response{
        parts: [
          call("add_item", "a", %{"sku" => "sku-1"}),
          call("add_item", "b", %{"sku" => "bad"}),
          call("add_item", "c", %{"sku" => "sku-3"})
        ]
      },
      ExAgent.Message.new_request([
        %Part.ToolReturn{tool_name: "add_item", tool_call_id: "a", content: "ok"},
        %Part.ToolReturn{
          tool_name: "add_item",
          tool_call_id: "b",
          content: "unknown SKU",
          status: :tool_error
        },
        %Part.ToolReturn{
          tool_name: "add_item",
          tool_call_id: "c",
          content: nil,
          status: :unknown
        }
      ])
    ]

    assert Cart.from_messages(messages) == ["sku-1"]
  end

  test "a failed tool call leaves checkout hidden until an add is confirmed" do
    parent = self()

    script = [
      offered(parent, {:tool_calls, [call("add_item", "1", %{"sku" => "bad"})]}),
      offered(parent, {:tool_calls, [call("add_item", "2", %{"sku" => "sku-9"})]}),
      offered(parent, {:tool_calls, [call("checkout", "3", %{})]}),
      offered(parent, "done")
    ]

    agent =
      ExAgent.new(
        model: %TestModel{script: script},
        tools: tools(),
        capabilities: [%CheckoutGate{}]
      )

    assert {:ok, %{output: "done", messages: messages}} = ExAgent.run(agent, "buy")

    for expected <- [
          ["add_item"],
          ["add_item"],
          ["add_item", "checkout"],
          ["add_item", "checkout"]
        ],
        do: assert_received({:offered, ^expected})

    assert Cart.from_messages(messages) == ["sku-9"]

    # The state lives in the history, so a later run starts from it.
    resumed =
      ExAgent.new(
        model: %TestModel{script: [offered(parent, "again")]},
        tools: tools(),
        capabilities: [%CheckoutGate{}]
      )

    assert {:ok, %{output: "again"}} = ExAgent.run(resumed, "more", message_history: messages)
    assert_received {:offered, ["add_item", "checkout"]}
  end
end
