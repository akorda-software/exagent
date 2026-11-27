defmodule ExAgent.MCP.Client.Requests do
  @moduledoc false

  alias ExAgent.MCP.{CatalogueCache, Modern, Trace}

  alias ExAgent.MCP.Client.{Catalogue, HTTPRequests, ToolCall}
  alias ExAgent.MCP.StreamableHTTP, as: HTTP

  def timeout(state, timer, id) do
    case Map.get(state.pending, id) do
      %{timer: ^timer, method: :delete} = request ->
        {:stop, :normal, finish_pending(state, id, HTTPRequests.http_timeout(request))}

      %{timer: ^timer} = request ->
        {:noreply, finish_pending(state, id, HTTPRequests.http_timeout(request))}

      _ ->
        {:noreply, state}
    end
  end

  def down(state, monitor) do
    cond do
      id = state.workers[monitor] ->
        pending = state.pending[id]

        result =
          cond do
            HTTP.now() >= pending.deadline -> HTTPRequests.http_timeout(pending)
            HTTP.abandon(pending.dispatch_gate) -> {:error, :http_worker_down}
            true -> {:error, :http_transport_error}
          end

        state = finish_pending(state, id, result)
        if pending.method == :delete, do: {:stop, :normal, state}, else: {:noreply, state}

      id = state.monitors[monitor] ->
        method = state.pending[id].method
        state = finish_pending(state, id, :no_reply)
        if method == :delete, do: {:stop, :normal, state}, else: {:noreply, state}

      match?(%{monitor: ^monitor}, state.catalogue_flight) ->
        id = state.catalogue_flight.id

        state =
          if is_map_key(state.pending, id),
            do: finish_pending(state, id, :no_reply),
            else: Catalogue.complete_catalogue_flight(state, id)

        {:noreply, state}

      true ->
        case Enum.find(state.controls, fn {_, control} -> control.monitor == monitor end) do
          {id, _} -> {:noreply, HTTPRequests.remove_control(state, id)}
          nil -> {:noreply, state}
        end
    end
  end

  def finish_pending(%{pending: pending} = state, id, reply) do
    case Map.pop(pending, id) do
      {nil, _} ->
        state

      {%{from: from, method: method, timer: timer, monitor: monitor} = request, pending} ->
        Process.cancel_timer(timer)
        Process.demonitor(monitor, [:flush])
        state = %{state | pending: pending, monitors: Map.delete(state.monitors, monitor)}
        state = Catalogue.maybe_invalidate_catalogue(state, method, reply)

        reply_to_caller =
          if reply == :no_reply, do: :no_reply, else: map_reply(method, reply, state, request)

        Trace.finish_client(Map.get(request, :span), reply_to_caller)
        if reply_to_caller != :no_reply, do: GenServer.reply(from, reply_to_caller)

        state = HTTPRequests.finish_http_worker(state, id, request, reply)

        if not match?({:ok, _, _, _, %{flight: ^id}, _}, reply_to_caller),
          do: Catalogue.complete_catalogue_flight(state, id),
          else: state
    end
  end

  defp map_reply("tools/call", :catalogue_stale, _state, _request), do: :catalogue_stale

  defp map_reply(method, reply, state, request) do
    case method do
      "tools/list" ->
        Catalogue.map_tools_reply(reply, state, request)

      "tools/call" ->
        reply
        |> ToolCall.tools_call_reply(request, state.protocol_version == Modern.version())
        |> unconfirmed_result(state)

      _ ->
        transport_receipt(reply)
    end
  rescue
    _ ->
      case method do
        "tools/list" -> {:error, :invalid_tools}
        "tools/call" -> {:error, {:result_unconfirmed, :invalid_tool_result}}
        _ -> {:error, :invalid_jsonrpc}
      end
  end

  defp unconfirmed_result({:error, reason}, %{http: nil})
       when reason in [:invalid_jsonrpc, :duplicate_json_key],
       do: {:error, {:result_unconfirmed, reason}}

  defp unconfirmed_result({:error, reason}, _state)
       when reason in [:invalid_tool_result, :invalid_task_result],
       do: {:error, {:result_unconfirmed, reason}}

  defp unconfirmed_result({:error, {:send_failed, _} = reason}, _state),
    do: {:error, {:result_unconfirmed, reason}}

  defp unconfirmed_result(reply, _state), do: transport_receipt(reply)

  defp transport_receipt({:error, reason})
       when reason in [:timeout, :http_worker_down, :session_invalidated],
       do: {:error, {:result_unconfirmed, reason}}

  defp transport_receipt(reply), do: reply

  def fail_all(state, reason) do
    state = %{state | ready: false, buffer: "", catalogue_cache: %CatalogueCache{}}
    state = Catalogue.clear_catalogue_flight(state)

    Enum.reduce(Map.keys(state.pending), state, fn id, state ->
      finish_pending(state, id, {:error, {:result_unconfirmed, reason}})
    end)
  end
end
