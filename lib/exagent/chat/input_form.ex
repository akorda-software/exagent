defmodule ExAgent.Chat.InputForm do
  @moduledoc stability: :stable
  @moduledoc """
  Present and answer a bounded flat MCP form on an authorized deferred call.

  **Stability — Stable.**

  Load the call from the authorized Server and resolve the agent and tool
  for its saved definition. For a delegated call, use the child definition
  from the root's inbox item. `present/2` runs the agent's tool-output guards
  on the form requests and returns form and field descriptors for display.
  The projection omits the peer's opaque state and the tool arguments.
  Render the strings as text.

  `responses/3` takes submitted strings in nested maps keyed by decimal
  form and field positions (starting at zero). It parses primitive values,
  checks the peer's schema and returns responses for the candidate MCP
  form-supply variant of `ExAgent.Server.supply_result/4`. Keep the original
  call server-side and project it again before parsing a submission.
  """

  alias ExAgent.Continuation.DeferredCall
  alias ExAgent.MCP.Input
  alias ExAgent.Message.Part.ToolReturn
  alias ExAgent.Run.Capabilities

  @type field :: %{
          name: String.t(),
          label: String.t(),
          description: String.t(),
          type: String.t(),
          required?: boolean(),
          choices: [{String.t(), String.t()}]
        }
  @type form :: %{id: String.t(), message: String.t(), fields: [field()]}

  @doc """
  Project flat forms after reviewing the peer's requests. The supported field
  types are `"string"`, `"integer"`, `"number"` and `"boolean"`.
  Each choice is a submitted string and its display label.

  An unsupported request or a missing MCP tool returns `:unsupported_mcp_form`.
  A guard that withholds the request returns `:input_form_withheld`.
  """
  @spec present(DeferredCall.t(), ExAgent.t()) ::
          {:ok, [form()]} | {:error, :unsupported_mcp_form | :input_form_withheld}
  def present(%DeferredCall{kind: :input} = call, %ExAgent{} = agent) do
    with %ExAgent.Tool{} = tool <- Enum.find(agent.tools, &(&1.name == call.tool_name)),
         true <- Input.tool?(tool),
         part = %ToolReturn{
           status: :deferred,
           tool_call_id: call.call_id,
           tool_name: call.tool_name,
           content: nil
         },
         state = %{guardrails: Capabilities.guardrails!(agent.capabilities), execution_scope: nil},
         {:ok, forms} <- Input.review(call.meta, part, state, false) do
      {:ok, forms}
    else
      {:error, :unsupported_mcp_form} = error -> error
      {:error, _} -> {:error, :input_form_withheld}
      _ -> {:error, :unsupported_mcp_form}
    end
  end

  def present(_, _), do: {:error, :unsupported_mcp_form}

  @doc """
  Parse submitted values from `present/2` for the same call.
  Omitted and empty optional fields are left out. Invalid submissions return
  `{:error, :invalid_mcp_input}`.
  """
  @spec responses(DeferredCall.t(), [form()], map()) ::
          {:ok, map()} | {:error, :invalid_mcp_input}
  def responses(%DeferredCall{kind: :input} = call, [_ | _] = forms, values)
      when is_map(values) and map_size(values) <= length(forms) do
    with {:ok, responses} <- read_forms(forms, values),
         {:ok, answers} <- Input.answers(call.meta, responses) do
      {:ok, answers}
    else
      _ -> {:error, :invalid_mcp_input}
    end
  end

  def responses(_, _, _), do: {:error, :invalid_mcp_input}

  defp read_forms(forms, values) do
    indexed(forms, values, &read_form/2, %{})
  end

  defp read_form(%{fields: fields, id: id}, submitted)
       when is_binary(id) and is_map(submitted) and map_size(submitted) <= length(fields) do
    with {:ok, content} <- indexed(fields, submitted, &read_field/2, nil),
         do: {:ok, id, %{"action" => "accept", "content" => content}}
  end

  defp read_form(_, _), do: :error

  defp indexed(entries, submitted, read, default) do
    entries
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, %{}, submitted}, fn {entry, position}, {:ok, values, left} ->
      {raw, left} = Map.pop(left, Integer.to_string(position), default)

      case read.(entry, raw) do
        {:ok, key, value} -> {:cont, {:ok, Map.put(values, key, value), left}}
        :omit -> {:cont, {:ok, values, left}}
        _ -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, values, left} when map_size(left) == 0 -> {:ok, values}
      _ -> :error
    end
  end

  defp read_field(%{required?: false}, raw) when raw in [nil, ""], do: :omit

  defp read_field(%{name: name, type: type}, raw)
       when is_binary(raw) and byte_size(raw) <= 4096 do
    with {:ok, value} <- primitive(type, raw), do: {:ok, name, value}
  end

  defp read_field(_, _), do: :error

  defp primitive("string", raw) do
    if String.valid?(raw), do: {:ok, raw}, else: :error
  end

  defp primitive("boolean", "true"), do: {:ok, true}
  defp primitive("boolean", "false"), do: {:ok, false}

  defp primitive("integer", raw) when byte_size(raw) <= 32 do
    case Integer.parse(raw) do
      {integer, ""} when abs(integer) <= 9_007_199_254_740_991 -> {:ok, integer}
      _ -> :error
    end
  end

  defp primitive("number", raw) when byte_size(raw) <= 32 do
    case ExAgent.Tool.JSON.decode_unique(raw) do
      {:ok, number} when is_number(number) -> {:ok, number}
      _ -> :error
    end
  end

  defp primitive(_, _), do: :error
end
