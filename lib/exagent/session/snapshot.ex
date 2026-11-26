defmodule ExAgent.Session.Snapshot do
  @moduledoc stability: :stable
  @moduledoc """
  JSON checkpoint of coordination data. Version 3 adds bounded continuation
  references; unbound sessions still write v2, and valid v1/v2 data remains readable.

  **Stability — Stable.**

  Custom Stores use `serialize/1`, `deserialize/1` and `validate/2` for the
  snapshots supplied by the Session. Decoding is data-only. The Session
  restores the policy explicitly supplied by the host. Custom policies opt in
  with `c:ExAgent.Session.TurnPolicy.snapshot/1` and
  `c:ExAgent.Session.TurnPolicy.restore_snapshot/3`. Participant refs and live
  processes stay in the runtime. JSON preserves application strings.
  """
  alias ExAgent.{SnapshotData, Session.PolicyCodec}

  defstruct [
    :session_id,
    :shared_state,
    :participants,
    :policy_mod,
    :policy_state,
    :current,
    :status,
    :saved_at,
    seq: 0,
    metadata: %{},
    continuations: [],
    version: 2,
    policy_version: 1,
    revision: 0
  ]

  @type t :: %__MODULE__{}
  @statuses [:created, :running, :paused, :closed, :done]

  @doc false
  def new(state) do
    unless Enum.all?(state.participants, fn {id, _} -> SnapshotData.id?(id) end) do
      raise ArgumentError, "persisted participant ids must be strings or integers"
    end

    case PolicyCodec.dump(state.policy_state) do
      {:ok, version, data} ->
        %__MODULE__{
          session_id: state.session_id,
          shared_state:
            ExAgent.Session.StateCodec.dump!(
              Map.get(state, :shared_state_codec),
              state.shared_state
            ),
          participants: Enum.map(state.participants, fn {id, p} -> %{id: id, kind: p.kind} end),
          policy_mod: Atom.to_string(state.policy_mod),
          policy_state: data,
          policy_version: version,
          current: state.current,
          status: state.status,
          seq: state.seq,
          metadata: SnapshotData.snapshot_metadata(state),
          continuations: ExAgent.Session.Continuations.dump(state),
          version: if(map_size(Map.get(state, :continuation_bindings, %{})) == 0, do: 2, else: 3),
          revision: state.revision,
          saved_at: DateTime.utc_now()
        }

      {:error, reason} ->
        raise ArgumentError, "cannot snapshot policy: #{inspect(reason)}"
    end
  end

  @doc "Encode a Session snapshot as portable JSON for a Store."
  @spec serialize(t()) :: binary()
  def serialize(%__MODULE__{} = snapshot),
    do: snapshot |> Map.from_struct() |> Jason.encode!()

  @doc "Decode stored JSON as a validated Session snapshot."
  @spec deserialize(binary()) :: {:ok, t()} | {:error, term()}
  def deserialize(binary), do: SnapshotData.decode(binary, &from_map/1)

  @doc "Validate a snapshot and check its session ID against the storage key."
  @spec validate(t(), String.t()) :: {:ok, t()} | {:error, term()}
  def validate(%__MODULE__{} = snapshot, expected_id) do
    with {:ok, snapshot} <- deserialize(serialize(snapshot)),
         true <- snapshot.session_id == expected_id do
      {:ok, snapshot}
    else
      false -> {:error, :snapshot_id_mismatch}
      {:error, _} = error -> error
    end
  rescue
    _ -> {:error, :invalid_snapshot}
  end

  def validate(_, _), do: {:error, :invalid_snapshot}

  @doc false
  def restore(snapshot, trusted_mod, context) do
    with :ok <- validate_policy(snapshot, trusted_mod),
         do:
           PolicyCodec.restore(
             trusted_mod,
             snapshot.policy_version,
             snapshot.policy_state,
             context
           )
  rescue
    _ -> {:error, :invalid_policy_state}
  catch
    _, _ -> {:error, :invalid_policy_state}
  end

  @doc false
  def validate_policy(snapshot, trusted_mod) do
    if snapshot.policy_mod == Atom.to_string(trusted_mod),
      do: :ok,
      else: {:error, :snapshot_policy_mismatch}
  end

  @doc false
  def from_map(map) do
    version = Map.get(map, "version", 1)
    status = Enum.find(@statuses, &(Atom.to_string(&1) == map["status"]))
    participants = map["participants"]

    cond do
      version not in [1, 2, 3] ->
        {:error, {:unsupported_snapshot_version, version}}

      not ExAgent.Session.Continuations.valid_data?(Map.get(map, "continuations", [])) or
        (version != 3 and Map.get(map, "continuations", []) != []) or
          (version == 3 and Map.get(map, "continuations", []) == []) ->
        {:error, :invalid_session_continuations}

      not is_binary(map["session_id"]) ->
        {:error, :invalid_session_id}

      is_nil(status) ->
        {:error, :invalid_status}

      not valid_participants?(participants) ->
        {:error, :invalid_participants}

      not SnapshotData.counter?(Map.get(map, "revision", 0)) ->
        {:error, :invalid_revision}

      not SnapshotData.counter?(Map.get(map, "seq", 0)) ->
        {:error, :invalid_seq}

      not is_map(Map.get(map, "metadata", %{})) ->
        {:error, :invalid_metadata}

      not is_binary(map["policy_mod"]) ->
        {:error, :invalid_policy_module}

      true ->
        with {:ok, date} <- SnapshotData.timestamp(map["saved_at"]),
             {:ok, data} <- policy_data(map, version) do
          roster =
            Enum.map(participants, fn p ->
              %{id: p["id"], kind: if(p["kind"] == "agent", do: :agent, else: :human)}
            end)

          current = map["current"]

          if (is_nil(current) or Enum.any?(roster, &(&1.id === current))) and
               (status != :running or not is_nil(current)) and
               (status not in [:created, :done] or is_nil(current)) do
            {:ok,
             %__MODULE__{
               session_id: map["session_id"],
               shared_state: map["shared_state"],
               participants: roster,
               policy_mod: map["policy_mod"],
               policy_state: data,
               policy_version: Map.get(map, "policy_version", 1),
               current: current,
               status: status,
               seq: Map.get(map, "seq", 0),
               revision: Map.get(map, "revision", 0),
               metadata: Map.get(map, "metadata", %{}),
               continuations:
                 ExAgent.Session.Continuations.normalize_data(Map.get(map, "continuations", [])),
               version: if(version == 3, do: 3, else: 2),
               saved_at: date
             }}
          else
            {:error, :invalid_current}
          end
        end
    end
  end

  defp policy_data(map, 1) do
    expected = map["policy_mod"]

    case map["policy_state"] do
      %{"__struct__" => ^expected} = data ->
        {:ok, Map.delete(data, "__struct__")}

      _ ->
        {:error, :invalid_policy_state}
    end
  end

  defp policy_data(map, version) when version in [2, 3] do
    if is_integer(map["policy_version"]) and map["policy_version"] > 0,
      do: {:ok, map["policy_state"]},
      else: {:error, :invalid_policy_version}
  end

  defp valid_participants?(participants) when is_list(participants) do
    Enum.all?(participants, fn
      %{"id" => id, "kind" => kind} -> SnapshotData.id?(id) and kind in ["agent", "human"]
      _ -> false
    end) and length(participants) == MapSet.size(MapSet.new(participants, & &1["id"]))
  end

  defp valid_participants?(_), do: false
end
