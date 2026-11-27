defmodule ExAgent.MCP.Client.Stdio do
  @moduledoc false

  alias ExAgent.MCP.{Protocol, Trace}

  alias ExAgent.MCP.Client.{Catalogue, Requests, ToolCall}

  @stdio_unix_env ~w(HOME LANG LC_ALL LC_CTYPE LOGNAME PATH SHELL TERM TMPDIR USER)c
  @stdio_windows_env ~w(
    APPDATA COMSPEC HOMEDRIVE HOMEPATH LOCALAPPDATA PATH PATHEXT PROCESSOR_ARCHITECTURE
    PROGRAMDATA SYSTEMDRIVE SYSTEMROOT TEMP TMP USERNAME USERPROFILE WINDIR
  )c
  @stdio_spawn_errors [:badarg, :eacces, :emfile, :enoent, :enomem, :enotdir, :system_limit]

  def validate_options(opts) do
    with {:ok, _} <- stdio_command(opts),
         {:ok, _} <- port_path(opts, :cd),
         {:ok, _} <- port_list(:args, Keyword.get(opts, :args, []), &port_string/1, []),
         {:ok, _} <- port_environment(opts),
         do: :ok
  end

  defp stdio_command(opts) do
    if Keyword.has_key?(opts, :pinned) and not Keyword.has_key?(opts, :command),
      do: {:ok, nil},
      else: port_path(opts, :command)
  end

  def init_stdio(opts, state, trace) do
    with {:ok, ref, send_fun} <- stdio_transport(opts) do
      initialize_stdio(%{state | transport_ref: ref, send_fun: send_fun}, trace)
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  defp stdio_transport(opts) do
    case Keyword.get(opts, :transport) do
      {fun, ref} when is_function(fun, 2) ->
        if is_port(ref), do: Process.flag(:trap_exit, true)
        {:ok, ref, fun}

      nil ->
        # A linked Port can exit as soon as it opens.
        Process.flag(:trap_exit, true)

        with {:ok, port} <- open_port(opts) do
          {:ok, port, fn ref, data -> true = Port.command(ref, data) end}
        end
    end
  end

  defp initialize_stdio(state, trace) do
    # Consume initialize synchronously. A known response followed by a broken
    # frame still completes initialize, then leaves Client alive but not ready,
    # just as when those bytes arrive as separate chunks.
    with {:ok, result, state, frame_error} <-
           request_sync(state, "initialize", handshake_params(state), trace),
         {:ok, version} <- stdio_initialize(state, result),
         :ok <- send_data(state, Protocol.encode_notification("notifications/initialized", %{})) do
      state = %{state | ready: true, protocol_version: version}

      if frame_error do
        close_transport(state)
        {:ok, Requests.fail_all(state, frame_error)}
      else
        {:ok, state}
      end
    else
      {:error, {:linked_exit, reason}} ->
        close_transport(state)
        if state.pin, do: {:linked_exit, reason}, else: {:stop, reason}

      {:error, reason} ->
        close_transport(state)
        {:stop, reason}
    end
  end

  defp stdio_initialize(%{pin: nil, execution_binding: :unbound}, result),
    do: Protocol.initialize_result(result, Protocol.stdio_protocol_versions())

  # A bound client requested its pinned revision; any other answer cannot carry
  # the persisted identity.
  defp stdio_initialize(state, result) do
    case Protocol.initialize_result(result, [stdio_version(state)]) do
      {:error, :unsupported_protocol_version} -> {:error, :mcp_protocol_binding_mismatch}
      other -> other
    end
  end

  defp stdio_version(%{pin: %{snapshot: %{"revision" => version}}}), do: version

  defp stdio_version(%{execution_binding: :unbound}), do: Protocol.stdio_protocol_version()

  defp stdio_version(%{execution_binding: binding}), do: binding["protocol_version"]

  # GenServer handles its parent's EXIT in the normal loop. During the inline
  # initialize receive we must do the same rather than await the request timeout.
  def parent_pid do
    case Process.get(:"$ancestors", []) do
      [pid | _] when is_pid(pid) -> pid
      [name | _] when is_atom(name) -> Process.whereis(name)
      _ -> nil
    end
  end

  defp handshake_params(state) do
    %{
      "protocolVersion" => stdio_version(state),
      "capabilities" => %{},
      "clientInfo" => %{"name" => "exagent", "version" => ExAgent.MCP.Protocol.client_version()}
    }
  end

  defp open_port(opts) do
    with {:ok, command} <- port_path(opts, :command),
         {:ok, cd} <- port_path(opts, :cd),
         {:ok, args} <- port_list(:args, Keyword.get(opts, :args, []), &port_string/1, []),
         {:ok, env} <- port_environment(opts) do
      options = [:binary, :use_stdio, :stream, :exit_status, args: args, env: env]
      options = if cd, do: [{:cd, cd} | options], else: options
      spawn_stdio(command, options)
    end
  end

  defp spawn_stdio(command, options) do
    {:ok, Port.open({:spawn_executable, command}, options)}
  catch
    :error, reason ->
      reason = if reason in @stdio_spawn_errors, do: reason, else: :spawn_failed
      {:error, {:stdio_spawn_failed, reason}}
  end

  defp port_environment(opts) do
    with {:ok, policy} <- environment_policy(Keyword.get_values(opts, :environment_policy)),
         {:ok, env} <- explicit_environment(Keyword.get_values(opts, :env)) do
      {:ok, inherited_environment(policy) ++ env}
    end
  end

  defp environment_policy([]), do: {:ok, :isolated}

  defp environment_policy([policy]) when policy in [:isolated, :inherit], do: {:ok, policy}

  defp environment_policy(_), do: {:error, {:invalid_option, :environment_policy}}

  defp explicit_environment([]), do: {:ok, []}

  defp explicit_environment([env]), do: port_list(:env, env, &port_env_pair/1, [])

  defp explicit_environment(_), do: {:error, {:invalid_option, :env}}

  defp inherited_environment(:inherit), do: []

  defp inherited_environment(:isolated) do
    {family, _} = :os.type()

    # OTP applies these removals to the environment at spawn, then applies
    # the caller's explicit overrides in order.
    for {name, _} <- :os.env(), not stdio_env_allowed?(name, family), do: {name, false}
  end

  defp stdio_env_allowed?(name, :win32), do: :string.uppercase(name) in @stdio_windows_env

  defp stdio_env_allowed?(name, _), do: name in @stdio_unix_env

  defp port_env_pair({name, value}) do
    with [_ | _] = name <- port_string(name),
         false <- ?= in name,
         value when is_list(value) or value == false <-
           if(value == false, do: false, else: port_string(value)) do
      {name, value}
    else
      _ -> :invalid
    end
  end

  defp port_env_pair(_), do: :invalid

  defp port_path(opts, key) do
    case opts[key] do
      optional when key == :cd and optional in [nil, false] ->
        {:ok, nil}

      value ->
        case port_string(value) do
          [_ | _] = path -> {:ok, path}
          _ -> {:error, {:invalid_option, key}}
        end
    end
  end

  defp port_list(_key, [], _convert, reversed), do: {:ok, Enum.reverse(reversed)}

  defp port_list(key, [value | rest], convert, reversed) do
    case convert.(value) do
      :invalid -> {:error, {:invalid_option, key}}
      converted -> port_list(key, rest, convert, [converted | reversed])
    end
  end

  defp port_list(key, _invalid, _convert, _reversed), do: {:error, {:invalid_option, key}}

  defp port_string(value) when is_binary(value) or is_list(value) do
    case :unicode.characters_to_list(value) do
      chars when is_list(chars) -> if 0 in chars, do: :invalid, else: chars
      _ -> :invalid
    end
  rescue
    ArgumentError -> :invalid
  end

  defp port_string(_), do: :invalid

  def receive_data(state, chunk) do
    {lines, state, frame_error} = receive_frames(state, chunk)
    {state, send_error} = dispatch_lines(lines, state, state, &dispatch_stdio_event/2)

    if reason = send_error || frame_error do
      close_transport(state)
      {:noreply, Requests.fail_all(state, reason)}
    else
      {:noreply, state}
    end
  end

  def close_transport(%{transport_ref: ref}) when is_port(ref) do
    Port.close(ref)
    :ok
  rescue
    ArgumentError -> :ok
  end

  def close_transport(_), do: :ok

  # A synchronous request used during init (before the GenServer loop is serving
  # calls): we send and then receive the matching response inline.
  defp request_sync(state, method, params, trace) do
    id = state.id
    deadline = System.monotonic_time(:millisecond) + state.timeout
    span = Trace.start_client(trace, method, params, id, params["protocolVersion"], :stdio)

    result =
      with {:ok, iod} <- encode_request(id, method, Trace.inject(params, span)),
           :ok <- send_data(state, iod) do
        await_response(%{state | id: id + 1}, id, deadline)
      end

    Trace.finish_client(span, result)
    result
  end

  # Store the caller and send. Replies arrive later in handle_info/2.
  def stdio_request(state, method, params, from, trace, contract) do
    if map_size(state.pending) >= state.max_pending do
      GenServer.reply(from, {:error, :busy})
      state
    else
      id = state.id
      monitor = Process.monitor(elem(from, 0))
      timer = :erlang.start_timer(state.timeout, self(), {:request_timeout, id})

      pending = %{
        from: from,
        method: method,
        monitor: monitor,
        timer: timer,
        image?: ToolCall.image_request?(state, method, params),
        result_validator: contract[:validator],
        catalogue_mode: contract[:catalogue_mode],
        catalogue_revision: contract[:catalogue]
      }

      state = %{
        state
        | id: id + 1,
          pending: Map.put(state.pending, id, pending),
          monitors: Map.put(state.monitors, monitor, id)
      }

      if contract[:single_flight] do
        case Catalogue.join_catalogue_flight(state, id, {:stdio, trace}) do
          {:reply, :ok, state} -> dispatch_stdio_request(state, id, params, trace)
          {:noreply, state} -> state
        end
      else
        dispatch_stdio_request(state, id, params, trace)
      end
    end
  end

  def dispatch_stdio_request(state, id, params, trace) do
    method = state.pending[id].method
    trace = if state.trace?, do: trace

    {span, owned_span} =
      Trace.dispatch_client(trace, method, params, id, state.protocol_version, :stdio)

    state =
      update_in(
        state.pending[id],
        &(&1 |> Map.delete(:catalogue_waiter) |> Map.put(:span, owned_span))
      )

    with {:ok, iod} <- encode_request(id, method, Trace.inject(params, span)),
         :ok <- send_data(state, iod) do
      state
    else
      {:error, reason} -> Requests.finish_pending(state, id, {:error, reason})
    end
  end

  defp encode_request(id, method, params) do
    {:ok, Protocol.encode_request(id, method, params)}
  rescue
    error -> {:error, {:encode_failed, error}}
  end

  defp send_data(state, iod) do
    case state.send_fun.(state.transport_ref, iod) do
      {:error, reason} -> {:error, {:send_failed, reason}}
      false -> {:error, {:send_failed, :rejected}}
      _ -> :ok
    end
  rescue
    error -> {:error, {:send_failed, {:exception, error}}}
  catch
    kind, reason -> {:error, {:send_failed, {kind, reason}}}
  end

  # Selective receive leaves other transports and unrelated mailbox messages
  # untouched. Preserve a trailing partial frame when initialize completes.
  defp await_response(%{transport_ref: ref, parent: parent} = state, id, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :timeout}
    else
      receive do
        {^ref, {:data, chunk}} ->
          {lines, state, frame_error} = receive_frames(state, chunk)

          # The peer may send more server requests in the initialize response chunk.
          case dispatch_lines(lines, state, :none, fn
                 :none, {:reply, ^id, reply} -> reply
                 found, _ -> found
               end) do
            {_, reason} when reason != nil -> {:error, reason}
            {{:ok, result}, nil} -> {:ok, result, state, frame_error}
            {{:error, _} = error, nil} -> error
            {:none, nil} when frame_error != nil -> {:error, frame_error}
            {:none, nil} -> await_response(state, id, deadline)
          end

        {:EXIT, ^ref, reason} when is_port(ref) ->
          {:error, {:port_exited, reason}}

        {:EXIT, ^parent, reason} when is_pid(parent) ->
          {:error, {:linked_exit, reason}}

        {:EXIT, _from, reason} when reason != :normal ->
          {:error, {:linked_exit, reason}}

        {^ref, {:exit_status, status}} ->
          {:error, {:server_exited, status}}

        {^ref, :eof} ->
          {:error, :eof}

        {^ref, {:eof, _}} ->
          {:error, :eof}
      after
        remaining -> {:error, :timeout}
      end
    end
  end

  defp dispatch_lines(lines, state, acc, on_reply, send_error \\ nil)

  defp dispatch_lines([], _state, acc, _on_reply, send_error), do: {acc, send_error}

  defp dispatch_lines([line | rest], state, acc, on_reply, send_error) do
    case Protocol.decode(line) do
      {kind, id}
      when kind in [:ping, :unsupported_request, :invalid_request] and is_nil(send_error) ->
        response = Protocol.server_request_response(kind, id)

        case send_data(state, [Jason.encode_to_iodata!(response), "\n"]) do
          :ok -> dispatch_lines(rest, state, acc, on_reply, nil)
          {:error, reason} -> dispatch_lines(rest, state, acc, on_reply, reason)
        end

      {:response, id, result} ->
        event = {:reply, id, {:ok, result}}
        dispatch_lines(rest, state, on_reply.(acc, event), on_reply, send_error)

      {:error_response, id, error} ->
        event = {:reply, id, error_reply(error)}
        dispatch_lines(rest, state, on_reply.(acc, event), on_reply, send_error)

      {:notification, "notifications/tools/list_changed", _} ->
        dispatch_lines(rest, state, on_reply.(acc, :catalogue_changed), on_reply, send_error)

      _ ->
        dispatch_lines(rest, state, acc, on_reply, send_error)
    end
  end

  # Server data/strings can contain credentials. Expose only the code, as HTTP.
  defp error_reply(%{"code" => code}), do: {:error, {:jsonrpc_error, code}}

  defp error_reply(reason), do: {:error, reason}

  defp dispatch_stdio_event(state, {:reply, id, reply}) do
    case state.pending[id] do
      %{catalogue_waiter: {:stdio, _}} -> state
      _ -> Requests.finish_pending(state, id, reply)
    end
  end

  defp dispatch_stdio_event(state, :catalogue_changed), do: Catalogue.invalidate_catalogue(state)

  defp receive_frames(state, chunk) do
    chunk = IO.iodata_to_binary(chunk)

    case split_lines(state.buffer, chunk, state.max_frame_bytes, []) do
      {:ok, lines, buffer} -> {lines, %{state | buffer: buffer}, nil}
      {:error, reason, lines} -> {lines, %{state | buffer: ""}, reason}
    end
  rescue
    ArgumentError -> {[], %{state | buffer: ""}, :invalid_transport_data}
  end

  defp split_lines(buffer, chunk, limit, lines) do
    case :binary.match(chunk, "\n") do
      {index, 1} when byte_size(buffer) + index <= limit ->
        {line, <<"\n", rest::binary>>} = :erlang.split_binary(chunk, index)
        split_lines("", rest, limit, [buffer <> line | lines])

      :nomatch when byte_size(buffer) + byte_size(chunk) <= limit ->
        # A small trailing sub-binary must not retain a much larger input chunk.
        carry = if buffer == "", do: :binary.copy(chunk), else: buffer <> chunk
        {:ok, Enum.reverse(lines), carry}

      _ ->
        {:error, {:frame_too_large, limit}, Enum.reverse(lines)}
    end
  end
end
