defmodule ExAgent.ErrorProjection do
  @moduledoc false

  # Export deliberately selected diagnostic fields, never a live struct dump.
  def reason(value), do: project(value, 0)
  def message(value) when is_binary(value), do: value

  def message({:continuation_checkpoint_failed, {:store_migration_required, version} = reason})
      when version in 1..7,
      do: message(reason)

  def message({:continuation_checkpoint_failed, {kind, _, _, _} = reason})
      when kind in [:format_level_required, :unsupported_store_format],
      do: message(reason)

  def message({:format_level_required, _, required, active})
      when is_integer(required) and is_integer(active),
      do: "This feature requires Store write level #{required}. The active level is #{active}."

  def message({:unsupported_store_format, _, required, known})
      when is_integer(required) and is_integer(known),
      do:
        "This Store data requires a reader for level #{required}. This binary reads up to #{known}."

  def message({:store_migration_required, version}) when version in 1..7 do
    %{unified_version: unified} = store_migration_details(version)

    "Apply unified ExAgent migration #{unified} to the configured table (Store SQL #{version})." <>
      store_migration_hint(version)
  end

  def message({:rate_limiter_migration_required, 1}),
    do: "Apply unified ExAgent migration 1 on the limiter Repo's search path (quota SQL 1)."

  def message(:spend_budget_policy_mismatch),
    do: "Reload the spend budget handle with the account's active limits."

  def message({:flow_manifest_limit, limit}) when is_integer(limit),
    do: "Flow manifest exceeds the limit of #{limit} items."

  def message({:flow_manifest_bytes_limit, limit}) when is_integer(limit),
    do: "Flow manifest exceeds the limit of #{limit} JSON bytes."

  def message({:workflow_tool_batch_checkpoint_limit, bytes, limit}) do
    "Durable tool batch needs #{bytes} checkpoint bytes including closure reserve " <>
      "(limit #{limit}). Increase continuation.max_checkpoint_bytes up to 8388608, " <>
      "lower the step's max_payload_bytes or reduce concurrent Flow branches."
  end

  def message({:invalid_flow_manifest, :invalid_list}),
    do: "Flow manifest must be a proper list."

  def message({:invalid_flow_manifest, {:invalid_item, index}}) when is_integer(index),
    do: "Flow manifest item at index #{index} must have a valid ID and JSON input."

  def message({:invalid_flow_manifest, {:duplicate_id, index}}) when is_integer(index),
    do: "Flow manifest item at index #{index} repeats an earlier ID."

  def message(value), do: value |> reason() |> inspect()

  def store_migration_details(version) when version in 1..7 do
    %{
      reason: :store_migration_required,
      version: version,
      unified_version: unified_version(version)
    }
  end

  defp unified_version(7), do: 3
  defp unified_version(_), do: 1

  defp store_migration_hint(4), do: " Run Store.Postgres.rebuild_run_headers/1 on existing rows."

  defp store_migration_hint(7),
    do: " Restore the pending timer index if the unified version is already recorded."

  defp store_migration_hint(_), do: ""

  # Exportable diagnostics are stricter than the runtime/UI projection above:
  # even plain string causes and tuple members can contain application secrets.
  def diagnostic(%ExAgent.RunError{reason: reason}), do: diagnostic(reason)
  def diagnostic(%ExAgent.CheckpointError{reason: reason}), do: diagnostic(reason)

  def diagnostic({:continuation_checkpoint_failed, {:store_migration_required, version} = reason})
      when version in [4, 7],
      do: diagnostic(reason)

  def diagnostic({:continuation_checkpoint_failed, {kind, _, _, _} = reason})
      when kind in [:format_level_required, :unsupported_store_format],
      do: diagnostic(reason)

  def diagnostic({kind, feature, required, level})
      when kind in [:format_level_required, :unsupported_store_format] and
             feature in [:store, :record, :run_header, :segments, :approval] and
             is_integer(required) and is_integer(level) do
    %{
      type: Atom.to_string(kind),
      feature: Atom.to_string(feature),
      required: required,
      level: level
    }
  end

  def diagnostic({:store_migration_required, version}) when version in [4, 5, 7],
    do: %{type: "store_migration_required", version: version}

  def diagnostic({:rate_limiter_migration_required, 1}),
    do: %{type: "rate_limiter_migration_required", version: 1}

  def diagnostic({:definition_incompatible, field})
      when field in [:kind, :definition, :policy, :model_ref, :handoff_policies, :tools, :output],
      do: %{type: "definition_incompatible", field: Atom.to_string(field)}

  def diagnostic(%ExAgent.RequestError{} = error) do
    %{
      type: "request_error",
      provider: provider(error.provider),
      status: if(is_integer(error.status) and error.status in 100..599, do: error.status)
    }
    |> Map.reject(fn {_, value} -> is_nil(value) end)
  end

  def diagnostic(%module{}), do: %{type: Atom.to_string(module)}

  def diagnostic(value) when is_tuple(value) do
    parts = Tuple.to_list(value)

    nested =
      Enum.find(parts, &(is_struct(&1, ExAgent.RequestError) or is_struct(&1, ExAgent.RunError)))

    if nested, do: diagnostic(nested), else: diagnostic(List.first(parts))
  end

  def diagnostic(value) when is_atom(value) and not is_nil(value),
    do: %{type: Atom.to_string(value)}

  def diagnostic(_), do: %{type: "operation_failed"}

  defp project(_, depth) when depth >= 8, do: "opaque"

  defp project(%ExAgent.RequestError{} = error, depth) do
    %{
      exception: "Elixir.ExAgent.RequestError",
      provider: provider(error.provider),
      status: if(is_integer(error.status) and error.status in 100..599, do: error.status),
      reason: category(error.reason, depth + 1)
    }
  end

  defp project(%ExAgent.RunError{reason: reason}, depth),
    do: %{exception: "Elixir.ExAgent.RunError", reason: project(reason, depth + 1)}

  defp project(%module{}, _), do: %{exception: Atom.to_string(module)}

  defp project({:retention_limit_exceeded, %{boundary: :stream, chunks: chunks, limit: limit}}, _)
       when is_integer(chunks) and chunks >= 0 and is_integer(limit) and limit >= 0,
       do: ["retention_limit_exceeded", %{boundary: "stream", chunks: chunks, limit: limit}]

  defp project({:retention_limit_exceeded, %{boundary: boundary, bytes: bytes, limit: limit}}, _)
       when boundary in [
              :response,
              :tool_return,
              :tool_program,
              :usage,
              :history,
              :input,
              :projection,
              :hook,
              :output,
              :error,
              :stream
            ] and is_integer(bytes) and bytes >= 0 and
              is_integer(limit) and limit >= 0,
       do: [
         "retention_limit_exceeded",
         %{boundary: Atom.to_string(boundary), bytes: bytes, limit: limit}
       ]

  defp project(value, depth) when is_tuple(value),
    do: value |> Tuple.to_list() |> Enum.take(16) |> Enum.map(&project(&1, depth + 1))

  defp project(value, _) when value in [nil, true, false], do: value
  defp project(value, _) when is_atom(value), do: Atom.to_string(value)
  defp project(value, _) when is_binary(value) or is_number(value), do: value
  defp project(_, _), do: "opaque"

  # Provider reasons are categories, not arbitrary response strings or configs.
  defp category(_, depth) when depth >= 8, do: "opaque"
  defp category(value, _) when value in [nil, true, false], do: value
  defp category(value, _) when is_atom(value), do: Atom.to_string(value)
  defp category(value, _) when is_number(value), do: value

  defp category(value, depth) when is_tuple(value),
    do: value |> Tuple.to_list() |> Enum.take(16) |> Enum.map(&category(&1, depth + 1))

  # An exception a custom model raised: its class, never its message or fields.
  defp category(%module{} = value, _) when is_exception(value),
    do: %{exception: Atom.to_string(module)}

  defp category(_, _), do: "opaque"

  defp provider(nil), do: nil
  defp provider(value) when is_atom(value), do: value |> Atom.to_string() |> provider()

  defp provider(value) when is_binary(value) do
    if byte_size(value) <= 64 and Regex.match?(~r/\A[A-Za-z0-9_.:-]+\z/, value),
      do: value,
      else: nil
  end

  defp provider(_), do: nil
end
