defmodule ExAgent.Mix.MCPLock do
  @moduledoc false

  alias ExAgent.MCP.{Client, Snapshot}

  @directory "priv/exagent/mcp"
  @suffix ".lock.json"

  def write(app, endpoint, directory \\ @directory) do
    with true <- endpoint?(endpoint) || {:error, :endpoint},
         {:ok, sources} <- sources(app),
         {:ok, source} <- Map.fetch(sources, endpoint),
         {:ok, bytes} <- capture(source) do
      path = path(directory, endpoint)
      with :ok <- write_file(path, bytes), do: {:ok, path}
    else
      :error -> {:error, :target}
      {:error, _} = error -> error
    end
  end

  def check(app, directory \\ @directory) do
    with {:ok, sources} <- sources(app),
         {:ok, files} <- list(directory) do
      endpoints =
        (Map.keys(sources) ++
           for(
             file <- files,
             String.ends_with?(file, @suffix),
             do: String.replace_suffix(file, @suffix, "")
           ))
        |> Enum.uniq()
        |> Enum.sort()

      cond do
        endpoints == [] ->
          {:error, :missing_lock}

        not Enum.all?(endpoints, &endpoint?/1) ->
          {:error, :invalid_lock}

        true ->
          Enum.reduce_while(endpoints, {:ok, 0}, fn endpoint, {:ok, count} ->
            case validate_file(directory, endpoint) do
              :ok -> {:cont, {:ok, count + 1}}
              {:error, reason} -> {:halt, {:error, {reason, endpoint}}}
            end
          end)
      end
    end
  end

  def action(:endpoint),
    do:
      "Use an endpoint ID of up to 128 ASCII letters, digits, hyphens and underscores, starting with a letter or digit."

  def action(:target),
    do: "Configure the endpoint under the host application's :exagent_mcp_lock setting."

  def action(:capture),
    do:
      "Verify the endpoint configuration, negotiated revision and live tool catalogue before capturing a lock."

  def action(:missing_lock),
    do: "Run mix exagent.mcp.lock ENDPOINT to record the MCP declarations."

  def action(:invalid_lock),
    do: "Restore the original canonical MCP lock or capture and review an update."

  def action(:lock_io), do: "Check filesystem access to #{@directory}."

  defp sources(app) do
    targets = Application.get_env(app, :exagent_mcp_lock, %{})

    if is_non_struct_map(targets) and Enum.all?(Map.keys(targets), &endpoint?/1),
      do: {:ok, targets},
      else: {:error, :target}
  end

  defp endpoint?(id) when is_binary(id),
    do: Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_-]{0,127}\z/, id)

  defp endpoint?(_), do: false

  defp path(directory, endpoint), do: Path.join(directory, endpoint <> @suffix)

  defp list(directory) do
    case File.ls(directory) do
      {:ok, _} = found -> found
      {:error, :enoent} -> {:ok, []}
      {:error, _} -> {:error, :lock_io}
    end
  end

  defp validate_file(directory, endpoint) do
    with {:ok, bytes} <-
           File.open(
             path(directory, endpoint),
             [:read, :binary],
             &IO.binread(&1, Snapshot.max_bytes() + 1)
           ),
         {:ok, _} <- Snapshot.decode(bytes) do
      :ok
    else
      {:error, :enoent} -> {:error, :missing_lock}
      {:error, :invalid_mcp_snapshot} -> {:error, :invalid_lock}
      {:error, _} -> {:error, :lock_io}
    end
  end

  defp capture(source) do
    opts =
      case source do
        {module, function, args} -> apply(module, function, args)
        opts -> opts
      end

    with true <- Keyword.keyword?(opts) and not Keyword.has_key?(opts, :pinned),
         {:ok, pool} <- transport(opts) do
      try do
        with {:ok, client} <- Client.start_link(opts) do
          try do
            Client.snapshot(client)
          after
            Client.close(client)
          end
        end
      after
        if pool, do: GenServer.stop(pool)
      end
    end
    |> case do
      {:ok, bytes} -> {:ok, bytes}
      _ -> {:error, :capture}
    end
  rescue
    _ -> {:error, :capture}
  end

  defp transport(opts) do
    if opts[:transport] == :streamable_http do
      with {:ok, _} <- Application.ensure_all_started(:finch) do
        finch = opts[:finch]

        if is_atom(finch) and not is_nil(finch) and is_nil(Process.whereis(finch)) do
          Finch.start_link(name: finch, pools: %{default: [protocols: [:http1]]})
        else
          {:ok, nil}
        end
      end
    else
      {:ok, nil}
    end
  end

  defp write_file(path, bytes) do
    tmp = path <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

    try do
      with :ok <- File.mkdir_p(Path.dirname(path)),
           :ok <- File.write(tmp, bytes, [:exclusive]),
           :ok <- File.rename(tmp, path) do
        :ok
      else
        {:error, _} -> {:error, :lock_io}
      end
    after
      File.rm(tmp)
    end
  end
end
