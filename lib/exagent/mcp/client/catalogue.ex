defmodule ExAgent.MCP.Client.Catalogue do
  @moduledoc false

  alias ExAgent.{ServerCall, Tool}
  alias ExAgent.MCP.{CatalogueCache, Modern, Snapshot, Trace}

  alias ExAgent.MCP.Client.{HTTPRequests, Requests, Stdio, ToolCall}
  alias ExAgent.MCP.StreamableHTTP, as: HTTP

  @max_tool_pages 32

  def verify_pin(client, check) do
    with {:ok, declarations, _, discovery} <-
           tool_catalogue(client, &Snapshot.declaration/2, {:verify_pin, check}) do
      result =
        ServerCall.read(
          client,
          {:verify_pin, check, discovery.scope, Enum.map(declarations, &elem(&1, 1))},
          :infinity
        )

      case result do
        {tag, {:mcp_catalogue_drift, details}} when tag in [:ok, :error] ->
          drift_event(details, tag)

        _ ->
          :ok
      end

      result
    end
  end

  defp drift_event(details, tag) do
    policy = if tag == :ok, do: :serve_pinned, else: :reject
    counts = for key <- [:added, :removed, :changed], into: %{}, do: {key, length(details[key])}

    :telemetry.execute([:exagent, :mcp, :catalogue, :drift], counts, %{
      revision: details.revision,
      on_drift: policy
    })
  end

  def snapshot(client) do
    case ServerCall.read(client, :snapshot, :infinity) do
      {:live, owner} ->
        with {:ok, declarations, _, discovery} <-
               tool_catalogue(owner, &Snapshot.declaration/2, :snapshot) do
          Snapshot.encode(
            discovery.version,
            discovery.tasks?,
            Enum.map(declarations, &elem(&1, 1))
          )
        end

      reply ->
        reply
    end
  end

  def tools(client) do
    result =
      case tool_catalogue(client, &ToolCall.discovered_tool/2, :discover) do
        :catalogue_stale -> tool_catalogue(client, &ToolCall.discovered_tool/2, :discover)
        reply -> reply
      end

    case result do
      {:ok, entries, _, _} -> {:ok, for({_, %Tool{} = tool} <- entries, do: tool)}
      :catalogue_stale -> {:error, :session_invalidated}
      {:error, _} = error -> error
    end
  end

  def tool_catalogue(client, prepare, mode) do
    first = read_tool_page(client, mode, nil)

    try do
      case tool_pages(client, prepare, mode, first, [], MapSet.new(), MapSet.new(), :first) do
        :catalogue_stale when mode == :snapshot or is_tuple(mode) ->
          {:error, :session_invalidated}

        reply ->
          reply
      end
    after
      case first do
        {:ok, _, _, _, %{client: owner, flight: flight}, _} ->
          GenServer.cast(owner, {:catalogue_finished, flight})

        _ ->
          :ok
      end
    end
  end

  defp read_tool_page(client, mode, cursor),
    do: ServerCall.read(client, {:tools, cursor, mode, Trace.capture()}, :infinity)

  defp next_tool_page(client, mode, cursor, %{scope: current}) do
    reply = read_tool_page(client, mode, cursor)

    case reply do
      {:ok, _, _, _, %{scope: scope}, _}
      when scope !== current and (mode == :snapshot or is_tuple(mode)) ->
        :catalogue_stale

      _ ->
        reply
    end
  end

  defp tool_pages(client, prepare, mode, reply, acc, names, cursors, candidate) do
    case reply do
      {:cached_tools, specs, discovery, revision} ->
        with {:ok, tools} <- map_tools(specs, discovery, prepare),
             do: {:ok, tools, revision, discovery}

      {:ok, specs, next, limit, discovery, hint} ->
        with {:ok, tools} <- map_tools(specs, discovery, prepare) do
          page_names = Enum.map(tools, &elem(&1, 0))
          names_after = MapSet.union(names, MapSet.new(page_names))
          acc = [tools | acc]
          candidate = CatalogueCache.collect(candidate, hint, specs)

          cond do
            MapSet.size(names_after) != MapSet.size(names) + length(page_names) ->
              {:error, :invalid_tools}

            limit != nil and MapSet.size(names_after) > limit ->
              {:error, :discovery_limit}

            next == nil ->
              remember_catalogue(discovery.client, candidate)

              {:ok, acc |> Enum.reverse() |> Enum.concat(),
               candidate && {candidate.revision, nil}, discovery}

            MapSet.member?(cursors, next) ->
              {:error, :invalid_tools}

            MapSet.size(cursors) + 2 > @max_tool_pages ->
              {:error, :discovery_limit}

            true ->
              tool_pages(
                client,
                prepare,
                mode,
                next_tool_page(client, mode, next, discovery),
                acc,
                names_after,
                MapSet.put(cursors, next),
                candidate
              )
          end
        end

      reply ->
        reply
    end
  end

  defp remember_catalogue(_client, nil), do: :ok

  defp remember_catalogue(client, candidate),
    do: ServerCall.read(client, {:remember_catalogue, candidate}, :infinity)

  def verify(state, check, scope, declarations) do
    if state.ready and match?(%{check: ^check}, state.pin) and scope === catalogue_scope(state) do
      {reply, state} = finish_pin_check(state, scope, declarations)
      {:reply, reply, state}
    else
      {:reply, {:error, :session_invalidated}, state}
    end
  end

  def pinned_tools(state, pin) do
    reply =
      case pin do
        %{policy: :reject, diagnostic: {:mcp_catalogue_drift, _} = error} ->
          {:error, error}

        _ ->
          tools = Enum.reject(pin.snapshot["tools"], &MapSet.member?(pin.blocked, &1["name"]))
          discovery = %{discovery(state) | pinned?: true, tasks?: pin.snapshot["tasks"]}
          {:cached_tools, tools, discovery, nil}
      end

    {:reply, reply, state}
  end

  def list_page(state, from, trace, page, mode, generation) do
    case page do
      nil ->
        list_tools(state, from, trace, %{}, catalogue_mode(state, mode, :first))

      {client, ^generation, cursor} when client == self() and is_binary(cursor) ->
        list_tools(
          state,
          from,
          trace,
          %{"cursor" => cursor},
          catalogue_mode(state, mode, :next)
        )

      _ ->
        {:reply, {:error, :session_invalidated}, state}
    end
  end

  def remember(state, candidate) do
    cache = CatalogueCache.remember(state.catalogue_cache, candidate, HTTP.now())
    {:reply, :ok, %{state | catalogue_cache: cache}}
  end

  def access(state, id, credential, worker, from) do
    case state.pending[id] do
      %{worker: ^worker, method: "tools/list", catalogue_mode: mode} = request ->
        state = observe_catalogue(state, credential)
        request = %{request | catalogue_revision: mode && state.catalogue_cache.revision}
        state = %{state | pending: Map.put(state.pending, id, request)}

        case mode do
          :reuse when not is_nil(state.catalogue_cache.snapshot) ->
            {:reply, :catalogue_hit, state}

          :reuse ->
            join_catalogue_flight(state, id, {:http, from})

          _ ->
            {:reply, :ok, state}
        end

      %{worker: ^worker, method: "tools/call", route_scope: scope, tool_name: name} ->
        state = observe_catalogue(state, credential)
        reply = with :ok <- check_route_scope(state, scope), do: pin_allows(state, name)
        {:reply, reply, state}

      _ ->
        {:reply, {:error, :session_invalidated}, state}
    end
  end

  def pin_allows(%{pin: nil}, _), do: :ok

  def pin_allows(%{pin: pin} = state, name) do
    cond do
      not state.ready or pin.scope !== catalogue_scope(state) ->
        {:error, :mcp_catalogue_unverified}

      pin.diagnostic && (pin.policy == :reject or MapSet.member?(pin.blocked, name)) ->
        {:error, pin.diagnostic}

      not MapSet.member?(pin.names, name) ->
        {:error, :mcp_tool_not_pinned}

      true ->
        :ok
    end
  end

  def begin_pin_check(%{pin: pin} = state) do
    check = make_ref()
    {{:verify_pin, self(), check}, %{state | pin: %{pin | check: check, scope: nil}}}
  end

  defp finish_pin_check(%{pin: pin} = state, scope, declarations) do
    if state.tasks? === pin.snapshot["tasks"] do
      {drift, blocked} = Snapshot.compare(pin.snapshot, declarations)

      reply =
        case {drift, pin.policy} do
          {nil, _} -> :ok
          {error, :reject} -> {:error, error}
          {diagnostic, :serve_pinned} -> {:ok, diagnostic}
        end

      {reply,
       %{state | pin: %{pin | check: nil, scope: scope, diagnostic: drift, blocked: blocked}}}
    else
      {{:error, :mcp_tasks_unavailable}, state}
    end
  end

  defp catalogue_scope(state), do: {state.generation, state.catalogue_cache.revision}

  # A bound discovery creates executable definitions for C7. It always reads
  # the peer; only direct routing on that client can use the catalogue cache.
  defp catalogue_mode(%{execution_binding: binding}, :discover, _) when binding != :unbound,
    do: nil

  defp catalogue_mode(_state, :snapshot, _), do: :fresh

  defp catalogue_mode(_state, {:verify_pin, _}, _), do: :fresh

  defp catalogue_mode(_state, :refresh_route, _), do: :fill

  defp catalogue_mode(_state, _mode, :first), do: :reuse

  defp catalogue_mode(_state, _mode, :next), do: :fill

  defp list_tools(%{http: nil} = state, from, trace, params, mode) do
    state = observe_catalogue(state, :fixed)

    if mode == :reuse and state.catalogue_cache.snapshot do
      {:reply, cached_tools(state), state}
    else
      revision = mode && state.catalogue_cache.revision

      {:noreply,
       Stdio.stdio_request(state, "tools/list", params, from, trace,
         catalogue: revision,
         catalogue_mode: mode,
         single_flight: mode == :reuse
       )}
    end
  end

  defp list_tools(state, from, trace, params, mode),
    do:
      {:noreply,
       HTTPRequests.http_request(state, "tools/list", params, from, trace, catalogue: mode)}

  defp observe_catalogue(state, credential) do
    endpoint = if state.http, do: state.http.url, else: state.transport_ref
    identity = {endpoint, state.protocol_version, state.session, state.generation, credential}

    cache =
      state.catalogue_cache
      |> CatalogueCache.observe(identity)
      |> CatalogueCache.expire(HTTP.now())

    set_catalogue(state, cache)
  end

  defp set_catalogue(state, cache) do
    changed? = state.catalogue_cache.revision != cache.revision
    state = %{state | catalogue_cache: cache}
    if changed?, do: release_catalogue_flight(state, :catalogue_stale), else: state
  end

  # The owner admits waiters after the transport proves its identity. They keep
  # their own caller monitor and request timer while the leader traverses pages.
  def join_catalogue_flight(state, id, waiter) do
    {caller, _} = state.pending[id].from

    case state.catalogue_flight do
      nil ->
        flight = %{id: id, caller: caller, monitor: Process.monitor(caller)}
        state = put_in(state.pending[id][:catalogue_flight], id)
        {:reply, :ok, %{state | catalogue_flight: flight}}

      %{caller: ^caller} ->
        {:reply, :ok, state}

      _ ->
        {:noreply, put_in(state.pending[id][:catalogue_waiter], waiter)}
    end
  end

  def complete_catalogue_flight(%{catalogue_flight: %{id: id}} = state, id) do
    cache = CatalogueCache.expire(state.catalogue_cache, HTTP.now())
    reply = if cache.snapshot, do: :catalogue_hit, else: :ok
    release_catalogue_flight(%{state | catalogue_cache: cache}, reply)
  end

  def complete_catalogue_flight(state, _id), do: state

  defp release_catalogue_flight(%{catalogue_flight: nil} = state, _reply), do: state

  defp release_catalogue_flight(state, reply) do
    state = clear_catalogue_flight(state)

    Enum.reduce(state.pending, state, fn {id, request}, state ->
      case request[:catalogue_waiter] do
        {:http, from} ->
          GenServer.reply(from, reply)
          update_in(state.pending[id], &Map.delete(&1, :catalogue_waiter))

        {:stdio, trace} when reply == :ok ->
          if Process.read_timer(request.timer),
            do: Stdio.dispatch_stdio_request(state, id, %{}, trace),
            else: Requests.finish_pending(state, id, {:error, :timeout})

        {:stdio, _trace} when reply == :catalogue_hit ->
          Requests.finish_pending(state, id, cached_tools(state))

        {:stdio, _trace} ->
          Requests.finish_pending(state, id, reply)

        nil ->
          state
      end
    end)
  end

  def clear_catalogue_flight(%{catalogue_flight: nil} = state), do: state

  def clear_catalogue_flight(state) do
    Process.demonitor(state.catalogue_flight.monitor, [:flush])
    %{state | catalogue_flight: nil}
  end

  defp check_route_scope(_state, nil), do: :ok

  defp check_route_scope(%{catalogue_cache: %{revision: revision}}, {revision, expires_at}) do
    if is_nil(expires_at) or expires_at > HTTP.now(), do: :ok, else: :catalogue_stale
  end

  defp check_route_scope(_state, _scope), do: :catalogue_stale

  # The protocol uses -32602 for both unknown tools and invalid parameters.
  # Refresh conservatively after a confirmed rejection, without retaining the
  # peer's error text or retrying a tool effect.
  def maybe_invalidate_catalogue(state, "tools/call", {:error, {:jsonrpc_error, code}})
      when code in [-32602, -32601, -32020],
      do: invalidate_catalogue(state)

  def maybe_invalidate_catalogue(state, _method, _reply), do: state

  def invalidate_catalogue(state),
    do: set_catalogue(state, CatalogueCache.invalidate(state.catalogue_cache))

  def cached_tools(state) do
    cache = state.catalogue_cache

    {:cached_tools, cache.snapshot.specs, discovery(state),
     {cache.revision, cache.snapshot.expires_at}}
  end

  defp discovery(state) do
    %{
      client: self(),
      binding: state.execution_binding,
      image_tools: state.image_tools,
      pinned?: false,
      scope: catalogue_scope(state),
      version: state.protocol_version,
      modern?: state.protocol_version == Modern.version(),
      tasks?: state.tasks?,
      trace:
        if(state.trace?, do: {state.protocol_version, if(state.http, do: :http, else: :stdio)})
    }
  end

  def map_tools_reply({:ok, _}, state, %{catalogue_mode: :fresh, catalogue_revision: revision})
      when revision != state.catalogue_cache.revision,
      do: :catalogue_stale

  def map_tools_reply({:ok, %{"tools" => tools} = result}, state, request) when is_list(tools) do
    case result["nextCursor"] do
      next when is_nil(next) or is_binary(next) ->
        # The caller bounds the whole catalogue across pages.
        page = if is_binary(next), do: {self(), state.generation, next}

        hint =
          if request.catalogue_mode != :fresh,
            do: CatalogueCache.page_hint(result, request.catalogue_revision)

        discovery = discovery(state)

        discovery =
          if hint && request[:catalogue_flight],
            do: Map.put(discovery, :flight, request.catalogue_flight),
            else: discovery

        {:ok, ExAgent.Retention.detach_slices(tools), page, state.http && state.http.max_tools,
         discovery, hint}

      _ ->
        {:error, :invalid_tools}
    end
  end

  def map_tools_reply({:ok, _}, _state, _request), do: {:error, :invalid_tools}

  def map_tools_reply({:error, {:result_unconfirmed, reason}}, _state, _request),
    do: {:error, reason}

  def map_tools_reply(reply, _state, _request), do: reply

  defp map_tools(specs, discovery, prepare) do
    Enum.reduce_while(specs, {:ok, []}, fn %{"name" => name} = spec, {:ok, acc} ->
      case prepare.(spec, discovery) do
        {:ok, value} -> {:cont, {:ok, [{name, value} | acc]}}
        {:error, :invalid_tools} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      error -> error
    end
  rescue
    _ -> {:error, :invalid_tools}
  end
end
