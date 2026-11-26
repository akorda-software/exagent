defmodule ExAgent.MCP.Client.Tasks do
  @moduledoc stability: :candidate
  @moduledoc """
  Host operations for the negotiated MCP Tasks extension.

  **Stability — Candidate.**

  Open an `ExAgent.MCP.Client` with `tasks: true` and protocol
  `"2026-07-28"`. The peer must advertise the extension. A started task
  belongs to that remote endpoint and principal.
  """

  alias ExAgent.{ServerCall, Tool}
  alias ExAgent.MCP.{Client, Modern, Protocol, Trace}
  alias ExAgent.MCP.StreamableHTTP, as: HTTP

  @default_task_poll_interval 500

  @doc """
  Dispatch a tool and return its ordinary result or `{:task, task}`.

  When both peers opt into Tasks, the server may
  return a task with a server-generated `"taskId"` and a suggested
  `"pollIntervalMs"`. Keep the handle in trusted host storage to follow it
  with `get_task/2` or signal cancellation with `cancel_task/2`.
  """
  @spec start_tool(Client.t(), String.t(), map()) ::
          {:task, map()}
          | {:ok, String.t()}
          | {:content, [map()]}
          | {:tool_error, String.t()}
          | {:error, term()}
  def start_tool(client, name, arguments) do
    case Client.dispatch_tool(client, name, arguments) do
      {:remote_task, _, task, _, _} -> {:task, task}
      reply -> reply
    end
  end

  @doc """
  Read an existing task by ID through the negotiated Tasks extension.

  The returned map has `"status"` and includes
  `"result"` for a completed task or the JSON-RPC error code for a failed one.
  It is for the trusted host. A lookup error leaves the original tool outcome
  unconfirmed. Honor the server's `"pollIntervalMs"` between reads.

  `{:error, :mcp_task_unknown}` means the peer rejected the task ID with
  JSON-RPC `-32602`. This covers invalid, unknown and expired task IDs.
  Use independent evidence to reconcile the original effect.
  """
  @spec get_task(Client.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def get_task(client, id), do: get_task(client, id, nil)

  @doc """
  Signal cancellation of an existing task by ID.

  `:ok` acknowledges the request. The remote task
  may still be working or may complete. Use `get_task/2` to observe its state.
  A peer rejection of the ID returns `{:error, :mcp_task_unknown}` as in
  `get_task/2`.
  """
  @spec cancel_task(Client.t(), String.t()) :: :ok | {:error, term()}
  def cancel_task(client, id) do
    with {:ok, result} <- task_request(client, "tasks/cancel", id, nil),
         do: Protocol.task_cancel_ack(result)
  end

  defp get_task(client, id, deadline) do
    with {:ok, result} <- task_request(client, "tasks/get", id, deadline),
         do: Protocol.task_state(result, id)
  end

  defp task_request(client, method, id, deadline) do
    if Protocol.task_id?(id) do
      request = {:task_request, method, id, deadline, Trace.capture()}

      case ServerCall.call(client, request, :infinity, :result_unconfirmed) do
        {:error, {:jsonrpc_error, -32602}} -> {:error, :mcp_task_unknown}
        reply -> reply
      end
    else
      {:error, :invalid_request}
    end
  end

  @doc false
  def complete({:remote_task, _, task, _, _}, :defer) do
    {:defer, %{"task_id" => task["taskId"], "poll_interval_ms" => poll_interval(task)}}
  end

  def complete({:remote_task, client, task, deadline, projection}, _mode),
    do: poll_task(client, task, deadline, projection)

  def complete(reply, _mode), do: reply

  defp poll_task(client, task, deadline, projection) do
    delay = if task["status"] == "working", do: poll_interval(task), else: 0

    if delay >= deadline - HTTP.now() do
      {:error, {:result_unconfirmed, :timeout}}
    else
      if delay > 0, do: Process.sleep(delay)

      case get_task(client, task["taskId"], deadline) do
        {:ok, %{"status" => "working"} = next} ->
          poll_task(client, next, deadline, projection)

        {:ok, %{"status" => "input_required"}} ->
          {:error, {:result_unconfirmed, :mcp_task_input_required}}

        {:ok, terminal} ->
          task_result(terminal, projection)

        {:error, {:result_unconfirmed, _}} = error ->
          error

        {:error, reason} ->
          {:error, {:result_unconfirmed, reason}}
      end
    end
  end

  defp poll_interval(task),
    do: max(Map.get(task, "pollIntervalMs", @default_task_poll_interval), 10)

  defp task_result(%{"status" => "completed", "result" => result}, {image?, validator}) do
    case result
         |> Protocol.project_tool_result(image?, true, validator)
         |> Protocol.validate_tool_result() do
      {:error, reason} -> {:error, {:result_unconfirmed, reason}}
      reply -> reply
    end
  end

  defp task_result(%{"status" => "failed", "error" => %{"code" => code}}, _) do
    if code in [Modern.unconfirmed_effect_code(), Protocol.unconfirmed_effect_code()],
      do: {:error, :result_unconfirmed},
      else: {:error, {:jsonrpc_error, code}}
  end

  defp task_result(%{"status" => "cancelled"}, _), do: {:error, :mcp_task_cancelled}

  @doc false
  def reconcile_result(client, id, projection) do
    with {:ok, %{"status" => status} = task} when status in ["completed", "failed", "cancelled"] <-
           get_task(client, id) do
      case task_result(task, projection) do
        {:ok, value} ->
          confirmed_task("succeeded", value)

        {:content, parts} ->
          confirmed_task("succeeded", %Tool.Content{parts: parts})

        {:tool_error, text} ->
          confirmed_task("tool_error", text)

        {:tool_result_schema_error, _} ->
          confirmed_task("tool_error", Tool.Result.schema_error())

        {:error, {:jsonrpc_error, _}} ->
          confirmed_task("failed", "The remote MCP task failed.")

        {:error, :mcp_task_cancelled} ->
          confirmed_task("failed", "The remote MCP task was cancelled.")

        _ ->
          :unknown
      end
    else
      _ -> :unknown
    end
  end

  defp confirmed_task(status, data), do: {:confirmed, %{"status" => status, "data" => data}}
end
