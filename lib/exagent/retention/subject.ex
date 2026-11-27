defmodule ExAgent.Retention.Subject do
  @moduledoc false

  alias ExAgent.{RuntimeIdentity, Store}
  alias ExAgent.Continuation.{Deferral, Record, Retry, Storage}
  alias ExAgent.Store.Scope

  @blocked_while_closing ~w(create start claim retry_effect supply_input reset_snapshot delete adopt)
  @sealed_admin ~w(recover reconcile reconcile_tool reconcile_model acknowledge_history cancel expire supply_result)

  def access(%Scope{store: {module, config}, namespace: namespace}, id, action) do
    with :ok <- RuntimeIdentity.validate(namespace, id),
         true <- Code.ensure_loaded?(module) and function_exported?(module, :retention_subject, 3) do
      Store.protect(fn -> module.retention_subject(config, {namespace, id}, action) end, :load)
    else
      false -> {:error, :unsupported_store_capability}
      {:error, _} = error -> error
    end
  end

  def open?(%Scope{} = store, id) do
    case access(store, id, :status) do
      {:ok, :open} -> :ok
      {:ok, phase} when phase in [:closing, :sealed] -> {:error, :subject_erased}
      {:error, :unsupported_store_capability} -> :ok
      {:error, _} = error -> error
      _ -> {:error, :invalid_store_return}
    end
  end

  def open?(_store, _id), do: :ok

  def same_store?(%Scope{store: {Store.Postgres, a}}, %Scope{store: {Store.Postgres, b}}),
    do: Store.Postgres.same_storage?(a, b)

  def same_store?(%Scope{store: {Store.ETS, a}}, %Scope{store: {Store.ETS, b}}),
    do: a == b or (:ets.info(a, :id) != :undefined and :ets.info(a, :id) == :ets.info(b, :id))

  def same_store?(a, b), do: a == b

  def key(encoded), do: :crypto.hash(:sha256, encoded) |> Base.encode16(case: :lower)

  def operation(%{"operation" => operation}), do: operation
  def operation(%{operation: operation}), do: operation
  def operation(_), do: nil

  def allow(:open, _), do: :ok

  def allow(:closing, {:transition, operation}) when operation not in @blocked_while_closing,
    do: :ok

  def allow(:closing, :snapshot), do: :ok
  def allow(:closing, {:admission, :lookup}), do: :ok
  def allow(:closing, {:admission, {:cancel, _, _}}), do: :ok
  def allow(:sealed, {:transition, operation}) when operation in @sealed_admin, do: :ok
  def allow(_, _), do: {:error, :subject_erased}

  def erasure(nil, _, _), do: {:ok, :deleted, :sealed, nil}

  def erasure(bytes, {_, :agent, _} = key, physical_id) do
    case Storage.checked_record(bytes, key) do
      {:ok, %Record.Checked{record: %{"execution" => execution} = record}} ->
        {outcome, phase} = eligibility(execution)
        {:ok, outcome, phase, record}

      {:error, :legacy_snapshot} ->
        with {:ok, _} <- Storage.snapshot(bytes, :agent, physical_id),
             do: {:ok, :deleted, :sealed, nil}

      {:error, _} = error ->
        error
    end
  end

  defp eligibility(%{"state" => "claimed"}), do: {{:retained, :active_claim}, :closing}

  defp eligibility(execution) do
    cond do
      Record.unresolved?(execution) -> {{:retained, :uncertain_effects}, :sealed}
      Deferral.open_external?(execution) -> {{:retained, :open_external_deferral}, :sealed}
      Retry.retention_blocked?(execution) -> {{:retained, :historical_uncertainty}, :sealed}
      true -> {:deleted, :sealed}
    end
  end
end
