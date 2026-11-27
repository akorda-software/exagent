defmodule ExAgent.MCP.Client.HTTPRequests do
  @moduledoc false

  alias ExAgent.MCP.{Binding, CatalogueCache, Modern, Protocol, Trace}

  alias ExAgent.MCP.Client.{Catalogue, Requests, ToolCall}
  alias ExAgent.MCP.StreamableHTTP, as: HTTP
  alias ExAgent.MCP.StreamableHTTP.Message, as: HTTPMessage

  def close(state, from) do
    state = state |> Requests.fail_all(:closed) |> stop_controls()

    if state.session do
      {:noreply, http_request(%{state | closing: true}, :delete, %{}, from, nil)}
    else
      {:stop, :normal, :ok, state}
    end
  end

  def task_request(state, method, id, deadline, trace, from) do
    cond do
      not state.tasks? ->
        {:reply, {:error, :mcp_tasks_unavailable}, state}

      deadline && deadline <= HTTP.now() ->
        {:reply, {:error, :timeout}, state}

      true ->
        {:noreply,
         http_request(state, method, %{"taskId" => id}, from, trace,
           tasks: true,
           deadline: deadline
         )}
    end
  end

  def handle_result(state, id, worker, result) do
    case state.pending[id] do
      %{worker: ^worker, deadline: deadline, method: method} = request ->
        result =
          if HTTP.now() >= deadline or result == {:error, :timeout},
            do: http_timeout(request),
            else: result

        state = http_result(state, id, result)
        if method == :delete, do: {:stop, :normal, state}, else: {:noreply, state}

      _ ->
        case state.controls[id] do
          %{worker: ^worker} ->
            state = remove_control(state, id)

            if result == {:error, :session_expired},
              do: {:noreply, invalidate_session(state)},
              else: {:noreply, state}

          _ ->
            {:noreply, state}
        end
    end
  end

  def http_timeout(request) do
    if HTTP.abandon(Map.get(request, :dispatch_gate)),
      do: {:error, :timeout},
      else: {:error, :http_pre_dispatch_timeout}
  end

  def finish_http_worker(state, id, %{worker: worker} = request, reply) do
    sent? = HTTP.abandon(request.dispatch_gate)
    Process.exit(worker, :kill)
    Process.demonitor(request.worker_monitor, [:flush])
    state = %{state | workers: Map.delete(state.workers, request.worker_monitor)}

    if sent? and reply in [:no_reply, {:error, :timeout}] and is_binary(request.method),
      do: cancel_request(state, id, request.trace_context),
      else: state
  end

  def finish_http_worker(state, _id, _request, _reply), do: state

  def http_request(state, method, params, from, trace, contract \\ []) do
    if map_size(state.pending) >= state.max_pending do
      GenServer.reply(from, {:error, :busy})
      state
    else
      id = state.id
      timeout = if method == :delete, do: state.http.control_timeout, else: state.timeout
      now = HTTP.now()
      deadline = min(now + timeout, contract[:deadline] || now + timeout)
      tasks? = state.tasks? and contract[:tasks] == true
      trace = if state.trace?, do: trace

      config =
        state.http
        |> HTTP.request_config(state.execution_binding)
        |> Map.merge(%{trace: trace, tasks?: tasks?, input?: contract[:input] == true})

      config =
        if method in ["tools/list", "tools/call"] do
          Map.put(
            config,
            :catalogue_observer,
            {self(), state.generation, id, state.catalogue_key}
          )
        else
          config
        end

      session = state.session
      routing = Keyword.get(contract, :routing, %{})
      wire_id = contract[:wire_id] || id

      fun = fn ->
        case method do
          :initialize -> HTTP.initialize(config, id, deadline)
          :delete -> HTTP.delete(config, session, deadline)
          _ -> HTTP.request(config, method, params, wire_id, session, deadline, routing)
        end
      end

      {worker, worker_monitor} = HTTP.spawn_request(self(), state.generation, id, deadline, fun)
      monitor = Process.monitor(elem(from, 0))
      timer = :erlang.start_timer(max(1, deadline - now), self(), {:request_timeout, id})

      pending = %{
        from: from,
        method: method,
        image?: ToolCall.image_request?(state, method, params),
        result_validator: contract[:validator],
        tool_name: params["name"],
        catalogue_mode: contract[:catalogue],
        catalogue_revision: nil,
        route_scope: contract[:route_scope],
        tasks?: tasks?,
        timer: timer,
        monitor: monitor,
        worker: worker,
        worker_monitor: worker_monitor,
        dispatch_gate: Map.get(config, :dispatch_gate),
        trace_context: Trace.parent_context(trace),
        deadline: deadline
      }

      %{
        state
        | id: id + if(method == :initialize and config.auto_version?, do: 2, else: 1),
          pending: Map.put(state.pending, id, pending),
          monitors: Map.put(state.monitors, monitor, id),
          workers: Map.put(state.workers, worker_monitor, id)
      }
    end
  end

  defp http_result(state, id, {:error, reason} = error)
       when reason in [:session_expired, :session_invalidated],
       do: state |> Requests.finish_pending(id, error) |> invalidate_session()

  defp http_result(state, id, {:error, _} = error), do: Requests.finish_pending(state, id, error)

  defp http_result(state, id, :catalogue_hit) do
    revision = state.pending[id].catalogue_revision
    cache = CatalogueCache.expire(state.catalogue_cache, HTTP.now())
    state = %{state | catalogue_cache: cache}

    reply =
      if cache.revision == revision and cache.snapshot,
        do: Catalogue.cached_tools(state),
        else: :catalogue_stale

    Requests.finish_pending(state, id, reply)
  end

  defp http_result(state, id, :catalogue_stale),
    do: Requests.finish_pending(state, id, :catalogue_stale)

  defp http_result(state, id, {:ok, result, session, version}) do
    http = %{state.http | protocol_version: version, auto_version?: false}

    state = %{
      state
      | ready: true,
        session: session,
        http: http,
        execution_binding: Binding.protocol(state.execution_binding, version),
        protocol_version: version,
        tasks?: version == Modern.version() and http.tasks and Protocol.tasks_advertised?(result)
    }

    {reply, state} = if state.pin, do: Catalogue.begin_pin_check(state), else: {:ok, state}
    Requests.finish_pending(state, id, reply)
  end

  defp http_result(state, id, {:ok, result, _session}) do
    case state.pending[id].method do
      :delete ->
        Requests.finish_pending(state, id, :ok)

      "tools/list" ->
        Requests.finish_pending(state, id, HTTPMessage.tools(result, state.http.max_tools))

      _method ->
        Requests.finish_pending(state, id, {:ok, result})
    end
  end

  defp invalidate_session(state) do
    state = state |> Requests.fail_all(:session_invalidated) |> stop_controls()
    %{state | session: nil, generation: state.generation + 1}
  end

  defp cancel_request(state, request_id, trace) do
    if state.http.protocol_version != Modern.version() and
         map_size(state.controls) < state.http.max_control_workers do
      id = make_ref()
      deadline = HTTP.now() + state.http.control_timeout

      config =
        state.http |> HTTP.request_config(state.execution_binding) |> Map.put(:trace, trace)

      session = state.session

      {worker, monitor} =
        HTTP.spawn_request(self(), state.generation, id, deadline, fn ->
          HTTP.notification(
            config,
            "notifications/cancelled",
            %{"requestId" => request_id},
            session,
            deadline
          )
        end)

      %{state | controls: Map.put(state.controls, id, %{worker: worker, monitor: monitor})}
    else
      state
    end
  end

  def remove_control(state, id) do
    {control, controls} = Map.pop(state.controls, id)
    Process.exit(control.worker, :kill)
    Process.demonitor(control.monitor, [:flush])
    %{state | controls: controls}
  end

  def stop_controls(state),
    do: Enum.reduce(Map.keys(state.controls), state, &remove_control(&2, &1))
end
