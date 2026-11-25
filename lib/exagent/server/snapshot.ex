defmodule ExAgent.Server.Snapshot do
  @moduledoc """
  Version 4 checkpoint of conversational data, with bounded readers for v1/v2/v3.

  Restores confirmed history and usage, not live models, tasks or external effects.
  `output_guarded` records the Server's history presentation policy. A missing
  value leaves the policy unknown. The owner keeps accepted display values in memory.
  The app supplies the live template. JSON rejects non-encodable values but does
  not redact secrets contained in messages, metadata or provider data.
  """
  alias ExAgent.{Message, SnapshotData}

  @derive Jason.Encoder
  @enforce_keys [:agent_id]
  defstruct version: 4,
            agent_id: nil,
            message_history: nil,
            usage: Message.Usage.to_map(nil),
            metadata: %{},
            output_guarded: nil,
            provider_state: nil,
            saved_at: nil,
            revision: 0

  @type t :: %__MODULE__{}

  @doc "Build a checkpoint from an agent ID and the current conversation data."
  @spec new(keyword()) :: t()
  def new(opts) do
    ExAgent.Options.validate!(
      opts,
      "Server.Snapshot",
      [
        :agent_id,
        :history,
        :usage,
        :metadata,
        :output_guarded,
        :provider_state,
        :revision
      ],
      [:agent_id]
    )

    build!(opts)
  end

  defp build!(opts) do
    map = %{
      "version" => 4,
      "agent_id" => opts[:agent_id],
      "message_history" => Message.to_json(Keyword.get(opts, :history, [])),
      "usage" => SnapshotData.usage_map(opts[:usage]),
      "metadata" => SnapshotData.json(Keyword.get(opts, :metadata, %{})),
      "output_guarded" => opts[:output_guarded],
      "provider_state" => SnapshotData.json(opts[:provider_state]),
      "revision" => Keyword.get(opts, :revision, 0),
      "saved_at" => DateTime.utc_now()
    }

    case from_map(map) do
      {:ok, snapshot} -> snapshot
      {:error, _} -> raise ArgumentError
    end
  catch
    _, _ ->
      raise ArgumentError, "expected portable Server.Snapshot fields and valid message history"
  end

  def serialize(%__MODULE__{} = snapshot), do: Jason.encode!(snapshot)

  def deserialize(binary), do: SnapshotData.decode(binary, &from_map/1)

  @doc "Validate snapshots returned by any Store, including custom implementations."
  def validate(%__MODULE__{} = snapshot, expected_id) do
    with {:ok, snapshot} <- deserialize(serialize(snapshot)),
         true <- snapshot.agent_id == expected_id do
      {:ok, snapshot}
    else
      false -> {:error, :snapshot_id_mismatch}
      {:error, _} = error -> error
    end
  rescue
    _ -> {:error, :invalid_snapshot}
  end

  def validate(_, _), do: {:error, :invalid_snapshot}

  def messages(%__MODULE__{message_history: nil}), do: {:ok, []}

  def messages(%__MODULE__{message_history: binary}) when is_binary(binary) do
    case Message.from_json(binary) do
      {:ok, _} = ok -> ok
      {:error, _} -> {:error, :invalid_history}
    end
  end

  def messages(_), do: {:error, :invalid_history}

  def usage_struct(%__MODULE__{usage: usage}),
    do: usage |> SnapshotData.usage_map() |> SnapshotData.usage_struct()

  @doc false
  def from_map(map) do
    version = Map.get(map, "version", 1)
    usage = Map.get(map, "usage", %{})

    usage =
      if version in [1, 2] and is_map(usage), do: Map.delete(usage, "accounting"), else: usage

    revision = Map.get(map, "revision", 0)

    cond do
      version not in [1, 2, 3, 4] ->
        {:error, {:unsupported_snapshot_version, version}}

      version != 4 and is_map(usage) and Map.has_key?(usage, "payload_omitted") ->
        {:error, :omission_requires_snapshot_v4}

      not (is_binary(map["agent_id"]) and String.valid?(map["agent_id"])) ->
        {:error, :invalid_agent_id}

      not SnapshotData.usage_valid?(usage) ->
        {:error, :invalid_usage}

      version in [3, 4] and not is_map(usage["accounting"]) ->
        {:error, :invalid_usage}

      not SnapshotData.counter?(revision) ->
        {:error, :invalid_revision}

      not is_map(Map.get(map, "metadata", %{})) ->
        {:error, :invalid_metadata}

      map["output_guarded"] not in [nil, true, false] ->
        {:error, :invalid_snapshot}

      not (is_nil(map["provider_state"]) or is_map(map["provider_state"])) ->
        {:error, :invalid_provider_state}

      true ->
        with {:ok, saved_at} <- SnapshotData.timestamp(map["saved_at"]) do
          snapshot = %__MODULE__{
            agent_id: map["agent_id"],
            message_history: map["message_history"],
            usage: usage |> SnapshotData.usage_struct() |> SnapshotData.usage_map(),
            metadata: Map.get(map, "metadata", %{}),
            output_guarded: map["output_guarded"],
            provider_state: map["provider_state"],
            saved_at: saved_at,
            revision: revision
          }

          with {:ok, _} <- messages(snapshot), do: {:ok, snapshot}
        end
    end
  end
end
