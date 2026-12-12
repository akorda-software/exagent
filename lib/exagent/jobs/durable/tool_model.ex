defmodule ExAgent.Jobs.Durable.ToolModel do
  @moduledoc false
  @behaviour ExAgent.Model
  alias ExAgent.Message
  alias ExAgent.Message.Part
  alias ExAgent.Tool.JSON

  # Keep the module, codec and identity of persisted v1 standalone jobs.
  defstruct [:name, stage: "dispatch", mode: :job]

  def agent(tool, mode) do
    ExAgent.new(model: %__MODULE__{name: tool.name, mode: mode}, tools: [tool])
  end

  def descriptor(tool, definition, policy, mode) do
    ref = if mode == :job, do: "exagent-tool-job", else: "exagent-tool-step"

    {agent(tool, mode),
     %{
       definition: definition,
       policy: policy,
       model_ref: %{"id" => ref, "version" => "1"},
       model_codec: codec()
     }}
  end

  def mark(metadata, %__MODULE__{mode: mode}) when mode in [:standalone, :step],
    do: Map.put(metadata, :standalone, true)

  def mark(metadata, _), do: metadata

  def codec do
    %{
      dump: fn model -> {:ok, %{"stage" => model.stage}} end,
      load: fn model, %{"stage" => stage} when stage in ["dispatch", "result"] ->
        {:ok, %{model | stage: stage}}
      end
    }
  end

  @impl true
  def model_name(_), do: "exagent-tool-job-v1"
  @impl true
  def system(_), do: "exagent"
  @impl true
  def profile(%{mode: mode}) when mode in [:standalone, :step],
    do: %ExAgent.ModelProfile{supports_tools: true, supports_image_tool_results: true}

  def profile(_), do: %ExAgent.ModelProfile{supports_tools: true}
  @impl true
  def continuation_binding(model), do: {:ok, %{"version" => 1, "tool" => model.name}}
  @impl true
  def validate_resume(_, _, _, _), do: :ok

  @impl true
  def request(%{stage: "dispatch"} = model, messages, _, _) do
    with %Part.User{content: text} when is_binary(text) <- List.last(List.last(messages).parts),
         {:ok, args} when is_map(args) <- JSON.decode_unique(text) do
      call = %Part.ToolCall{tool_name: model.name, tool_call_id: "job-tool", args: args}

      {:ok, Message.new_response([call], finish_reason: :tool_calls), %{model | stage: "result"}}
    else
      _ -> result(model, "invalid_arguments", nil)
    end
  end

  def request(%{stage: "result"} = model, messages, _, _) do
    case Enum.find(
           List.last(messages).parts,
           &match?(%Part.ToolReturn{tool_call_id: "job-tool"}, &1)
         ) do
      %Part.ToolReturn{status: status, content: content} ->
        result(model, Atom.to_string(status), content)

      _ ->
        result(model, "invalid_result", nil)
    end
  end

  defp result(%{mode: :step} = model, "succeeded", %ExAgent.Tool.Content{parts: parts}),
    do: finish(model, Jason.encode!(parts))

  defp result(%{mode: :step} = model, "succeeded", value), do: finish(model, Jason.encode!(value))
  defp result(%{mode: :step}, status, _), do: {:error, {:tool_step_status, status}}

  defp result(%{mode: :standalone} = model, "invalid_arguments", _),
    do: finish(model, "invalid_arguments")

  defp result(%{mode: :standalone} = model, _, _), do: finish(model, "done")

  defp result(model, status, value) do
    text = Jason.encode!(%{"status" => status, "content" => value})

    text =
      if byte_size(text) > 65_536 do
        # Even six-byte JSON escaping of each preview byte fits the finish field.
        Jason.encode!(%{
          "status" => status,
          "content" => ExAgent.Jobs.result_text(value, 8_192),
          "content_truncated" => true,
          "original_json_bytes" => byte_size(text)
        })
      else
        text
      end

    finish(model, text)
  end

  defp finish(model, text),
    do: {:ok, Message.new_response([%Part.Text{content: text}], finish_reason: :stop), model}
end
