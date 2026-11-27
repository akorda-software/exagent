defmodule ExAgent.MCP.Snapshot do
  @moduledoc stability: :candidate
  @moduledoc """
  Verified declarations for a pinned MCP client.

  **Stability — Candidate.**

  Capture a lock with `ExAgent.MCP.Client.snapshot/1`. Its SHA-256 covers
  canonical JSON for `schema_version`, `revision`, `tasks` and `tools`.
  Object keys are sorted and the order of declarations and schema arrays is
  preserved. The file adds the lowercase digest as `sha256`. It contains
  only the named declaration fields and the negotiated revision and Tasks mode.
  """

  alias ExAgent.Continuation.Record
  alias ExAgent.MCP.{Modern, Protocol}
  alias ExAgent.Tool.JSON

  @fields ~w(name description inputSchema outputSchema annotations)
  @max_bytes 8 * 1024 * 1024

  @type t :: %{
          required(String.t()) => 1 | String.t() | boolean() | [map()]
        }

  @doc """
  Decode canonical lock bytes of at most 8 MiB and verify their SHA-256.
  Duplicate keys, unsupported revisions and inconsistent declarations fail
  with `{:error, :invalid_mcp_snapshot}`.
  """
  @spec decode(binary()) :: {:ok, t()} | {:error, :invalid_mcp_snapshot}
  def decode(bytes) when is_binary(bytes) and byte_size(bytes) <= @max_bytes do
    with {:ok, ordered} <- JSON.decode_ordered(bytes),
         {:ok, %{"sha256" => sha256} = snapshot} <- JSON.unique_value(ordered),
         {^sha256, data} <- Map.pop(snapshot, "sha256"),
         {:ok, ^bytes} <- encode_data(data) do
      {:ok, snapshot}
    else
      _ -> {:error, :invalid_mcp_snapshot}
    end
  end

  def decode(_), do: {:error, :invalid_mcp_snapshot}

  @doc false
  def max_bytes, do: @max_bytes

  @doc false
  def encode(revision, tasks?, tools),
    do:
      encode_data(%{
        "schema_version" => 1,
        "revision" => revision,
        "tasks" => tasks?,
        "tools" => tools
      })

  defp encode_data(
         %{"schema_version" => 1, "revision" => revision, "tasks" => tasks, "tools" => tools} =
           data
       )
       when map_size(data) == 4 and is_boolean(tasks) and is_list(tools) do
    with true <-
           revision in (Protocol.http_protocol_versions() ++ Protocol.stdio_protocol_versions()),
         true <- !tasks or revision == Modern.version(),
         true <- Enum.all?(tools, &declaration?/1),
         true <- length(Enum.uniq_by(tools, & &1["name"])) == length(tools),
         {:ok, digest} <- Record.digest(data),
         {:ok, bytes} <- Record.canonical(Map.put(data, "sha256", digest)),
         true <- byte_size(bytes) <= @max_bytes do
      {:ok, bytes}
    else
      _ -> {:error, :invalid_mcp_snapshot}
    end
  end

  defp encode_data(_), do: {:error, :invalid_mcp_snapshot}

  @doc false
  def declaration(spec, _discovery) do
    declaration = Map.take(spec, @fields)
    if declaration?(declaration), do: {:ok, declaration}, else: {:error, :invalid_tools}
  end

  defp declaration?(%{"name" => name} = spec) do
    is_binary(name) and byte_size(name) in 1..128 and String.valid?(name) and
      Map.keys(spec) -- @fields == [] and
      (is_nil(spec["description"]) or is_binary(spec["description"])) and
      optional?(spec, "inputSchema", &(is_map(&1) or is_boolean(&1))) and
      optional?(spec, "outputSchema", &is_map/1) and
      optional?(spec, "annotations", &is_map/1)
  end

  defp declaration?(_), do: false

  defp optional?(spec, key, valid?), do: not Map.has_key?(spec, key) or valid?.(spec[key])

  @doc false
  def compare(snapshot, live) do
    pinned = Map.new(snapshot["tools"], &{&1["name"], &1})
    live = Map.new(live, &{&1["name"], &1})
    added = Enum.sort(Map.keys(live) -- Map.keys(pinned))
    removed = Enum.sort(Map.keys(pinned) -- Map.keys(live))

    changed =
      for {name, spec} <- pinned,
          Map.has_key?(live, name) and live[name] !== spec,
          do: name

    blocked =
      Enum.reduce(changed, MapSet.new(removed), fn name, blocked ->
        if Map.delete(pinned[name], "description") === Map.delete(live[name], "description"),
          do: blocked,
          else: MapSet.put(blocked, name)
      end)

    case {added, removed, changed} do
      {[], [], []} ->
        {nil, blocked}

      _ ->
        details = %{
          added: added,
          removed: removed,
          changed: Enum.sort(changed),
          revision: snapshot["revision"]
        }

        {{:mcp_catalogue_drift, details}, blocked}
    end
  end
end
