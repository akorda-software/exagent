defmodule ExAgent.Server.Snapshot do
  @moduledoc stability: :stable
  @moduledoc """
  Version 4 checkpoint of conversational data, with bounded readers for v1/v2/v3.

  **Stability — Stable.**

  Restores confirmed history and usage, not live models, tasks or external effects.
  `output_guarded` records the Server's history presentation policy. A missing
  value leaves the policy unknown. A guarded snapshot can include
  `accepted_rows`, ordered pairs of zero-based message positions and accepted
  display text. A missing field has no evidence of acceptance.
  Custom Stores use `serialize/1`, `deserialize/1` and `validate/2` for
  the snapshots supplied by the Server.
  The app supplies the live template. The checkpoint can contain application
  data in its messages, accepted rows, metadata and provider data.
  """
  alias ExAgent.{Message, SnapshotData}
  alias ExAgent.Server.AcceptedRows

  @enforce_keys [:agent_id]
  defstruct version: 4,
            agent_id: nil,
            message_history: nil,
            usage: Message.Usage.to_map(nil),
            metadata: %{},
            output_guarded: nil,
            accepted_rows: nil,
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
        :accepted_rows,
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
      "accepted_rows" => opts[:accepted_rows],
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

  @doc "Encode a Server snapshot as portable JSON for a Store."
  @spec serialize(t()) :: binary()
  def serialize(%__MODULE__{} = snapshot), do: Jason.encode!(snapshot)

  @doc "Decode stored JSON as a validated Server snapshot."
  @spec deserialize(binary()) :: {:ok, t()} | {:error, term()}
  def deserialize(binary) do
    with {:ok, {snapshot, _}} <- deserialize_with_history(binary), do: {:ok, snapshot}
  end

  @doc false
  def deserialize_with_history(binary), do: SnapshotData.decode(binary, &from_map_with_history/1)

  @doc "Validate a snapshot and check its agent ID against the storage key."
  @spec validate(t(), String.t()) :: {:ok, t()} | {:error, term()}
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
    with {:ok, {snapshot, _}} <- from_map_with_history(map), do: {:ok, snapshot}
  end

  defp from_map_with_history(map) do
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

      not is_nil(map["accepted_rows"]) and (version != 4 or map["output_guarded"] != true) ->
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
            accepted_rows: map["accepted_rows"],
            provider_state: map["provider_state"],
            saved_at: saved_at,
            revision: revision
          }

          with {:ok, history} <- messages(snapshot),
               true <- AcceptedRows.valid?(snapshot.accepted_rows, history) do
            {:ok, {snapshot, history}}
          else
            false -> {:error, :invalid_snapshot}
            {:error, _} = error -> error
          end
        end
    end
  end
end

defimpl Jason.Encoder, for: ExAgent.Server.Snapshot do
  def encode(%{accepted_rows: nil} = snapshot, opts) do
    fields = snapshot |> Map.from_struct() |> Map.delete(:accepted_rows)
    Jason.Encode.map(fields, opts)
  end

  def encode(snapshot, opts), do: Jason.Encode.map(Map.from_struct(snapshot), opts)
end
