defmodule ExAgent.Test.MCPHTTPServer do
  @moduledoc false
  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
  def url(server), do: GenServer.call(server, :url)
  def journal(server), do: GenServer.call(server, :journal)
  def handler(server, fun), do: GenServer.call(server, {:handler, fun})
  def release(worker, response), do: send(worker, {:response, response})

  def json(id, result, headers \\ []),
    do:
      {200, [{"content-type", "application/json"} | headers],
       Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "result" => result})}

  def initialize(id, session \\ "fixture-session") do
    json(
      id,
      %{
        "protocolVersion" => "2025-06-18",
        "capabilities" => %{"tools" => %{}},
        "serverInfo" => %{"name" => "fixture", "version" => "1"}
      },
      [{"mcp-session-id", session}]
    )
  end

  def normal(%{method: "DELETE"}), do: {405, [], ""}
  def normal(%{json: %{"method" => "initialize", "id" => id}}), do: initialize(id)

  def normal(%{json: %{"method" => "tools/list", "id" => id}}),
    do:
      json(id, %{
        "tools" => [
          %{
            "name" => "echo",
            "inputSchema" => %{
              "type" => "object",
              "properties" => %{"text" => %{"type" => "string"}},
              "required" => ["text"]
            }
          }
        ]
      })

  def normal(%{json: %{"method" => "tools/call", "id" => id, "params" => params}}),
    do:
      json(id, %{
        "content" => [%{"type" => "text", "text" => params["arguments"]["text"] || "ok"}]
      })

  def normal(_), do: {202, [], ""}

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    {:ok, socket} =
      :gen_tcp.listen(0, [
        :binary,
        active: false,
        packet: :raw,
        ip: {127, 0, 0, 1},
        reuseaddr: true
      ])

    {:ok, {_, port}} = :inet.sockname(socket)
    server = self()
    tls = Keyword.get(opts, :tls_options)
    acceptor = spawn_link(fn -> accept(socket, server, tls) end)

    {:ok,
     %{
       socket: socket,
       acceptor: acceptor,
       owner: Keyword.fetch!(opts, :owner),
       handler: Keyword.get(opts, :handler, &normal/1),
       port: port,
       journal: [],
       workers: MapSet.new()
     }}
  end

  @impl true
  def handle_call(:url, _, state), do: {:reply, "http://127.0.0.1:#{state.port}/mcp", state}
  def handle_call(:journal, _, state), do: {:reply, Enum.reverse(state.journal), state}
  def handle_call({:handler, fun}, _, state), do: {:reply, :ok, %{state | handler: fun}}

  def handle_call({:request, request, worker}, _, state) do
    send(state.owner, {:mcp_request, self(), worker, request})
    response = state.handler.(request)
    {:reply, response, %{state | journal: [request | state.journal]}}
  end

  def handle_call({:worker, worker}, _, state) do
    Process.monitor(worker)
    {:reply, :ok, %{state | workers: MapSet.put(state.workers, worker)}}
  end

  @impl true
  def handle_info({:socket_closed, worker}, state) do
    send(state.owner, {:mcp_socket_closed, self(), worker})
    {:noreply, state}
  end

  def handle_info({:DOWN, _, :process, worker, _}, state),
    do: {:noreply, %{state | workers: MapSet.delete(state.workers, worker)}}

  def handle_info({:EXIT, _, _}, state), do: {:noreply, state}

  @impl true
  def terminate(_, state) do
    :gen_tcp.close(state.socket)
    Process.exit(state.acceptor, :kill)
    Enum.each(state.workers, &Process.exit(&1, :kill))
  end

  defp accept(listener, server, tls) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        worker =
          spawn(fn ->
            receive do
              {:socket, sock} -> connection(sock, server, tls)
            end
          end)

        :ok = GenServer.call(server, {:worker, worker})
        :ok = :gen_tcp.controlling_process(socket, worker)
        send(worker, {:socket, socket})
        accept(listener, server, tls)

      {:error, :closed} ->
        :ok
    end
  end

  defp connection(socket, server, tls) do
    try do
      {:ok, {transport, socket} = connection} = connect(socket, tls)
      {:ok, head, rest} = headers(connection, "")
      [request_line | header_lines] = String.split(head, "\r\n")
      [method, path, version] = String.split(request_line, " ")

      headers =
        Map.new(header_lines, fn line ->
          [name, value] = String.split(line, ":", parts: 2)
          {String.downcase(name), String.trim(value)}
        end)

      length = String.to_integer(Map.get(headers, "content-length", "0"))
      {:ok, body} = body(connection, rest, length)

      request = %{
        method: method,
        path: path,
        version: version,
        headers: headers,
        body: body,
        json:
          if(
            body != "" and
              not String.starts_with?(headers["content-type"] || "", "multipart/form-data"),
            do: Jason.decode!(body)
          )
      }

      response = GenServer.call(server, {:request, request, self()})

      try do
        respond(connection, response)
      after
        transport.close(socket)
      end
    after
      :gen_tcp.close(socket)
      send(server, {:socket_closed, self()})
    end
  end

  defp connect(socket, nil), do: {:ok, {:gen_tcp, socket}}

  # Finch makes a real CONNECT to this listener for regional HTTPS providers.
  # The TLS connection ends here and is never forwarded to the requested host.
  defp connect(socket, tls) do
    with {:ok, "CONNECT " <> _, ""} <- headers({:gen_tcp, socket}, ""),
         :ok <- :gen_tcp.send(socket, "HTTP/1.1 200 Connection Established\r\n\r\n"),
         {:ok, socket} <- :ssl.handshake(socket, tls, 5_000) do
      {:ok, {:ssl, socket}}
    end
  end

  defp headers({transport, socket} = connection, bytes) do
    case :binary.split(bytes, "\r\n\r\n") do
      [head, rest] ->
        {:ok, head, rest}

      [_] ->
        with {:ok, chunk} <- transport.recv(socket, 0, 5_000),
             do: headers(connection, bytes <> chunk)
    end
  end

  defp body(_, bytes, length) when byte_size(bytes) >= length,
    do: {:ok, binary_part(bytes, 0, length)}

  defp body({transport, socket} = connection, bytes, length) do
    with {:ok, chunk} <- transport.recv(socket, 0, 5_000),
         do: body(connection, bytes <> chunk, length)
  end

  defp respond({transport, socket} = connection, :hold) do
    control = if transport == :gen_tcp, do: :inet, else: :ssl
    control.setopts(socket, active: :once)

    receive do
      {:response, response} ->
        control.setopts(socket, active: false)
        respond(connection, response)

      {:tcp_closed, ^socket} ->
        :ok

      {:tcp_error, ^socket, _} ->
        :ok

      {:ssl_closed, ^socket} ->
        :ok

      {:ssl_error, ^socket, _} ->
        :ok
    after
      10_000 -> :ok
    end
  end

  defp respond(_socket, :disconnect), do: :ok

  # Run a real Plug request on the connection worker. The listener stays
  # available for the authenticated second POST of an elicitation exchange.
  defp respond({:gen_tcp, socket} = connection, {:plug, fun}) do
    case fun.(socket) do
      :chunked -> :gen_tcp.send(socket, "0\r\n\r\n")
      response -> respond(connection, response)
    end
  end

  defp respond(connection, {:stream, chunks, tail}),
    do: respond(connection, {:stream, "text/event-stream", chunks, tail})

  defp respond({transport, socket} = connection, {:stream, content_type, chunks, tail}) do
    :ok =
      transport.send(
        socket,
        response_head(200, [
          {"content-type", content_type},
          {"transfer-encoding", "chunked"},
          {"connection", "close"}
        ])
      )

    Enum.each(chunks, fn chunk ->
      transport.send(socket, [Integer.to_string(byte_size(chunk), 16), "\r\n", chunk, "\r\n"])
    end)

    if tail == :hold, do: respond(connection, :hold), else: transport.send(socket, "0\r\n\r\n")
  end

  defp respond({transport, socket} = connection, {:informational, blocks, final}) do
    :ok =
      transport.send(
        socket,
        Enum.map(blocks, fn {status, headers} -> response_head(status, headers) end)
      )

    respond(connection, final)
  end

  defp respond({transport, socket}, {status, headers, body}) do
    headers = headers ++ [{"content-length", to_string(byte_size(body))}, {"connection", "close"}]
    transport.send(socket, [response_head(status, headers), body])
  end

  defp response_head(status, headers) do
    [
      "HTTP/1.1 #{status} Fixture\r\n",
      Enum.map(headers, fn {k, v} -> [k, ": ", v, "\r\n"] end),
      "\r\n"
    ]
  end
end
