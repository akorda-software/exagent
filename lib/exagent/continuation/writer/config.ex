defmodule ExAgent.Continuation.Writer.Config do
  @moduledoc false

  alias ExAgent.{Retention, Store}
  alias ExAgent.Continuation.{Authority, Budget, Lease, Record}
  alias ExAgent.Message.Usage

  # Documented agent configuration keys (see the durability guide).
  @agent_keys ~w(store id durability definition policy model_ref model_codec expires_at
                 lease_ms deadline_at active_time_limit_ms max_checkpoint_bytes
                 rehydrate_tools retain_failed_turn)a
  # Set by ExAgent.Server for the runs it owns; its `:continuation` option rejects them.
  @runtime_keys ~w(on_writer on_snapshot_fence on_stale_lease snapshot_fence request_id snapshot_base_usage
                   snapshot_metadata snapshot_output_guarded snapshot_history_limit job_result attempt_id)a

  def config(nil), do: {:ok, nil}

  def config(%{kind: :composition} = config) do
    allowed =
      ~w(kind composition store id definition policy durability expires_at lease_ms deadline_at active_time_limit_ms max_checkpoint_bytes on_writer)a

    with true <- Enum.all?(Map.keys(config), &(&1 in allowed)),
         {:ok, binding} <- ExAgent.Coordination.Composition.trusted_binding(config[:composition]),
         true <- config[:definition] === Map.take(binding, ~w(id version)),
         true <- Record.reference?(config[:policy]) and Record.text?(config[:id]),
         true <- Map.has_key?(config, :expires_at),
         true <-
           Record.nullable_timestamp?(config[:expires_at]) and
             Record.nullable_timestamp?(config[:deadline_at]),
         true <- Lease.duration?(config[:lease_ms]),
         true <- Budget.valid?(Budget.new(config[:active_time_limit_ms])),
         true <-
           is_integer(Map.get(config, :max_checkpoint_bytes, Record.max_bytes())) and
             Map.get(config, :max_checkpoint_bytes, Record.max_bytes()) in 1..Record.max_bytes(),
         true <- is_nil(config[:on_writer]) or is_function(config[:on_writer], 1),
         :ok <- Store.require_continuation(config[:store], config[:durability]) do
      {:ok, config}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_continuation_configuration}
    end
  end

  def config(config) when is_map(config) do
    with true <- Enum.all?([:definition, :policy, :model_ref], &Record.reference?(config[&1])),
         %{dump: dump, load: load} = codec <- config[:model_codec],
         true <- Record.exact?(codec, [:dump, :load]),
         true <- is_function(dump, 1) and is_function(load, 2),
         true <- is_nil(config[:rehydrate_tools]) or is_function(config[:rehydrate_tools], 1) do
      agent_runtime_config(config)
    else
      _ -> {:error, :invalid_continuation_configuration}
    end
  end

  def config(_), do: {:error, :invalid_continuation_configuration}

  def agent_runtime_config(config) do
    with true <- Enum.all?(Map.keys(config), &(&1 in (@agent_keys ++ @runtime_keys))),
         true <- Record.text?(config[:id]) and Map.has_key?(config, :expires_at),
         true <-
           Record.nullable_timestamp?(config[:expires_at]) and
             Record.nullable_timestamp?(config[:deadline_at]),
         true <- Lease.duration?(config[:lease_ms]),
         true <- Budget.valid?(Budget.new(config[:active_time_limit_ms])),
         true <-
           is_integer(Map.get(config, :max_checkpoint_bytes, Record.max_bytes())) and
             Map.get(config, :max_checkpoint_bytes, Record.max_bytes()) in 1..Record.max_bytes(),
         true <- is_boolean(Map.get(config, :retain_failed_turn, false)),
         true <- runtime_values?(config),
         :ok <- Store.require_continuation(config[:store], config[:durability]) do
      {:ok, config}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_continuation_configuration}
    end
  end

  # Keys that ExAgent.Server adds to an agent configuration for its own runs.
  def runtime_keys, do: @runtime_keys

  defp runtime_values?(config) do
    (is_nil(config[:on_writer]) or is_function(config[:on_writer], 1)) and
      (is_nil(config[:on_snapshot_fence]) or is_function(config[:on_snapshot_fence], 2)) and
      (is_nil(config[:on_stale_lease]) or is_function(config[:on_stale_lease], 0)) and
      valid_fence?(config[:snapshot_fence]) and
      config[:job_result] in [nil, true] and
      (is_nil(config[:request_id]) or Record.text?(config[:request_id])) and
      (is_nil(config[:attempt_id]) or Record.text?(config[:attempt_id])) and
      (is_nil(config[:snapshot_base_usage]) or match?(%Usage{}, config[:snapshot_base_usage])) and
      (is_nil(config[:snapshot_metadata]) or is_map(config[:snapshot_metadata])) and
      (is_nil(config[:snapshot_history_limit]) or
         Retention.limit?(config[:snapshot_history_limit])) and
      config[:snapshot_output_guarded] in [nil, true, false]
  end

  defp valid_fence?(nil), do: true

  defp valid_fence?(:absent), do: true

  defp valid_fence?({:fork_seed, digest}), do: Record.text?(digest)

  defp valid_fence?(%{record_id: id, revision: rev}),
    do: is_binary(id) and is_integer(rev) and rev >= 0

  defp valid_fence?(_), do: false

  def snapshot_fence(nil), do: :absent

  def snapshot_fence(record) do
    # A pause and final output can share a model step (and snapshot revision).
    {:ok, digest} = Record.digest(record["snapshot"])
    %{record_id: record["record_id"], revision: record["snapshot"]["revision"], digest: digest}
  end

  def check_fence(%{snapshot_fence: expected}, record) do
    if expected == snapshot_fence(record), do: :ok, else: {:error, :superseded}
  end

  def check_fence(_, _), do: :ok

  def bind_run_options(opts) do
    if config = opts[:continuation] do
      config = ExAgent.Testing.bind_policy(config, opts[:fixture])
      bind_deadline(Keyword.put(opts, :continuation, config), config)
    else
      opts
    end
  end

  defp bind_deadline(opts, config) do
    if is_map(config) and is_integer(opts[:deadline]) and
         Record.nullable_timestamp?(Map.get(config, :deadline_at)) do
      utc =
        max(
          System.system_time(:millisecond) + opts[:deadline] - System.monotonic_time(:millisecond),
          0
        )

      deadline = if is_integer(config[:deadline_at]), do: min(utc, config.deadline_at), else: utc
      Keyword.put(opts, :continuation, Map.put(config, :deadline_at, deadline))
    else
      opts
    end
  end

  def deadline(opts) do
    case opts[:continuation] do
      nil ->
        opts[:deadline]

      config ->
        now = System.monotonic_time(:millisecond)

        remaining =
          case opts[:continuation_record] do
            nil ->
              config[:active_time_limit_ms]

            r ->
              r["execution"]["progress"]
              |> Budget.tighten(config[:active_time_limit_ms])
              |> get_in(["active_budget", "remaining_ms"])
          end

        Authority.minimum(opts[:deadline], if(remaining, do: now + remaining))
    end
  end
end
