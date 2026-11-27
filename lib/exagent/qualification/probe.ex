defmodule ExAgent.Qualification.Probe do
  @moduledoc false

  alias ExAgent.Message.{Part, Response}

  @marker %{"marker" => "seven"}
  @receipt "RECEIPT_SEVEN"
  @output %{"label" => "accepted", "count" => 7}

  def marker, do: @marker
  def receipt, do: @receipt
  def output, do: @output

  def marker_tool(on_call, marker_schema \\ %{type: "string", enum: ["seven"]}) do
    ExAgent.Tool.new(
      name: "record_marker",
      description: "Record one synthetic marker and return its receipt.",
      parameters_json_schema: %{
        type: "object",
        properties: %{marker: marker_schema},
        required: ["marker"],
        additionalProperties: false
      },
      takes_ctx: false,
      max_retries: 0,
      call: fn %{"marker" => marker} ->
        on_call.(marker)
        {:ok, @receipt}
      end
    )
  end

  def calls(messages) do
    for %Response{} = response <- messages, call <- Response.tool_calls(response), do: call
  end

  def returns(messages) do
    for message <- messages, %Part.ToolReturn{} = receipt <- message.parts, do: receipt
  end

  def tool_prompt do
    "Call record_marker exactly once with marker seven. After receiving its tool result, reply with exactly the receipt returned by that tool. Do not call any tool again."
  end
end
