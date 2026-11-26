defmodule ExAgent.MCP.StreamableHTTP.Direct do
  @moduledoc false

  # Finch publishes the request (including all of its headers) in telemetry.
  # The credential route owns an HTTP/1.1 connection with no such event source.
  def stream(method, config, headers, body, acc, receive_part) do
    uri = URI.parse(config.url)
    scheme = if uri.scheme == "https", do: :https, else: :http
    path = (uri.path || "/") <> if(uri.query, do: "?" <> uri.query, else: "")
    remaining = acc.deadline - System.monotonic_time(:millisecond)

    with true <- remaining > 0,
         {:ok, conn} <-
           Mint.HTTP.connect(scheme, uri.host, uri.port,
             protocols: [:http1],
             mode: :passive,
             transport_opts: [timeout: remaining, nodelay: true]
           ) do
      try do
        upload(conn, method, path, headers, body, acc, receive_part)
      after
        Mint.HTTP.close(conn)
      end
    else
      false -> {:ok, %{acc | error: :timeout}}
      {:error, %Mint.TransportError{reason: :timeout}} -> {:ok, %{acc | error: :timeout}}
      {:error, _} -> {:error, acc}
    end
  end

  # Once the owner gives up before the upload, the worker cannot start it.
  def new_gate, do: :atomics.new(1, [])
  def abandon(nil), do: true
  def abandon(gate), do: :atomics.compare_exchange(gate, 1, 0, 2) == 1

  def claim_upload(gate, deadline) do
    System.monotonic_time(:millisecond) < deadline and
      :atomics.compare_exchange(gate, 1, 0, 1) in [:ok, 1]
  end

  defp upload(conn, method, path, headers, body, acc, receive_part) do
    method = if method == :post, do: "POST", else: "DELETE"
    {headers, initial_body} = upload_params(headers, body, acc.phase)

    if claim_upload(acc.config.dispatch_gate, acc.deadline) do
      case Mint.HTTP.request(conn, method, path, headers, initial_body) do
        {:ok, conn, ref} when initial_body == :stream ->
          acc = %{acc | body_started?: true}

          with {:ok, conn} <- Mint.HTTP.stream_request_body(conn, ref, body),
               {:ok, conn} <- Mint.HTTP.stream_request_body(conn, ref, :eof) do
            recv(conn, ref, acc, receive_part, :headers)
          else
            {:error, _, _} -> {:error, acc}
          end

        {:ok, conn, ref} ->
          recv(conn, ref, acc, receive_part, :headers)

        {:error, _, _} ->
          {:error, acc}
      end
    else
      {:ok, %{acc | error: :timeout}}
    end
  end

  defp upload_params(headers, body, :request),
    do: {[{"content-length", Integer.to_string(byte_size(body))} | headers], :stream}

  defp upload_params(headers, body, _phase), do: {headers, body}

  defp recv(conn, ref, acc, receive_part, next_headers) do
    remaining = acc.deadline - System.monotonic_time(:millisecond)

    if remaining > 0 do
      case Mint.HTTP.recv(conn, 0, remaining) do
        {:ok, conn, parts} ->
          case reduce(parts, ref, acc, receive_part, next_headers) do
            {:cont, acc, next_headers} -> recv(conn, ref, acc, receive_part, next_headers)
            terminal -> terminal
          end

        {:error, _, _, parts} ->
          case reduce(parts, ref, acc, receive_part, next_headers) do
            {:cont, acc, _} -> {:error, acc}
            terminal -> terminal
          end
      end
    else
      {:ok, %{acc | error: :timeout}}
    end
  end

  defp reduce([], _, acc, _, next_headers), do: {:cont, acc, next_headers}
  defp reduce([{:done, ref} | _], ref, acc, _, _), do: {:ok, acc}
  defp reduce([{:error, ref, _} | _], ref, acc, _, _), do: {:error, acc}

  defp reduce([{kind, ref, value} | rest], ref, acc, receive_part, next_headers)
       when kind in [:status, :headers, :data] do
    field = if kind == :headers, do: next_headers, else: kind

    case receive_part.({field, value}, acc) do
      {:cont, acc} ->
        next_headers =
          case kind do
            :status -> :headers
            :headers -> :trailers
            :data -> :trailers
          end

        reduce(rest, ref, acc, receive_part, next_headers)

      {:halt, acc} ->
        {:ok, acc}
    end
  end
end
