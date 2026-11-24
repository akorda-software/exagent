defmodule G2.InputBudget do
  use ExAgent.Capability
  @limit 16_384
  def measure(req) do
    messages = req.messages

    tool = fn t ->
      %{
        name: t.name,
        description: t.description,
        parameters: %{
          type: "object",
          required: ["arguments"],
          additionalProperties: false,
          properties: %{arguments: t.parameters_json_schema}
        }
      }
    end

    projection = %{
      messages_json: ExAgent.Message.to_json(messages),
      function_tools: Enum.map(req.tools, tool),
      output_tools: Enum.map(req.output.tools, tool),
      native_schema: if(req.output.object, do: req.output.object.json_schema)
    }

    {byte_size(Jason.encode!(projection)), length(messages)}
  end

  def before_model_request(_, req, _ctx) do
    {bytes, count} = measure(req)
    accepted = bytes <= @limit and count <= 10

    File.write!(
      G2.path("input-metrics.jsonl"),
      Jason.encode!(%{bytes: bytes, messages: count, accepted: accepted}) <> "\n",
      [:append]
    )

    unless accepted, do: raise("synthetic input budget exceeded before model IO")
    {:ok, req}
  end
end
