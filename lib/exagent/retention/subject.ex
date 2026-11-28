defmodule ExAgent.Retention.Subject do
  @moduledoc false

  alias ExAgent.{Options, RuntimeIdentity, Store}
  alias ExAgent.Continuation.{Deferral, Record, Retry, Storage}

  @blocked_while_closing ~w(create start claim retry_effect supply_input wake_timer reset_snapshot delete adopt)
  @sealed_admin ~w(recover reconcile reconcile_tool reconcile_model acknowledge_history cancel expire supply_result)

  @kinds [:agent, :session, :composition, :flow]
  @max_ttl 4_294_967_295

  @spec validate!(Store.t() | module() | nil, atom(), String.t(), String.t()) ::
          {Store.scoped(), atom(), String.t()}
  def validate!(raw_store, kind, id, label) do
    {store, namespace} =
      case Store.scope_parts(Store.normalize(raw_store)) do
        {:ok, store, _, namespace} -> {store, namespace}
        :error -> Options.invalid!(label, :store, "a scoped ExAgent.Store")
      end

    Options.check!(kind in @kinds, label, :kind, ":agent, :session, :composition or :flow")

    Options.check!(
      RuntimeIdentity.validate(namespace, id) == :ok,
      label,
      :id,
      "a subject ID"
    )

    {store, kind, id}
  end

  def valid_ttl?(:infinity), do: true
  def valid_ttl?(ttl), do: is_integer(ttl) and ttl in 1..@max_ttl

  @spec access(Store.scoped(), String.t(), term()) :: term()
  def access(store, id, action), do: access(store, :agent, id, action)

  @spec access(Store.scoped(), atom(), String.t(), term()) :: term()
  def access(store, kind, id, action) do
    with {:ok, _, {module, config}, namespace} <- Store.scope_parts(store),
         :ok <- RuntimeIdentity.validate(namespace, id),
         true <- Code.ensure_loaded?(module) and function_exported?(module, :retention_subject, 3) do
      Store.protect(
        fn -> module.retention_subject(config, {namespace, kind, id}, action) end,
        :load
      )
    else
      :error -> raise FunctionClauseError, module: __MODULE__, function: :access, arity: 4
      false -> {:error, :unsupported_store_capability}
      {:error, _} = error -> error
    end
  end

  def open?(store, id), do: open?(store, :agent, id)

  def open?(store, kind, id) do
    case Store.scope_parts(store) do
      {:ok, scope, _, _} -> subject_status(scope, kind, id)
      :error -> :ok
    end
  end

  defp subject_status(store, kind, id) do
    case access(store, kind, id, :status) do
      {:ok, %{phase: :open}} -> :ok
      {:ok, %{phase: phase}} when phase in [:closing, :sealed] -> {:error, :subject_erased}
      {:error, :unsupported_store_capability} -> :ok
      {:error, _} = error -> error
      _ -> {:error, :invalid_store_return}
    end
  end

  def current_fence?(store, kind, id, token) do
    case access(store, kind, id, :status) do
      {:ok, %{phase: phase, fence: ^token}} -> phase in [:closing, :sealed]
      _ -> false
    end
  end

  # Structural roots already use the agent-keyed C7 format.
  def physical({namespace, kind, id}) when kind in @kinds do
    kind = if kind == :session, do: :session, else: :agent
    with {:ok, encoded} <- RuntimeIdentity.key(namespace, kind, id), do: {:ok, {kind, encoded}}
  end

  def snapshot_operation(:agent), do: :snapshot
  def snapshot_operation(:session), do: :session_snapshot

  def same_store?(a, b) do
    case {Store.scope_parts(a), Store.scope_parts(b)} do
      {{:ok, _, {Store.Postgres, first}, _}, {:ok, _, {Store.Postgres, second}, _}} ->
        Store.Postgres.same_storage?(first, second)

      {{:ok, _, {Store.ETS, first}, _}, {:ok, _, {Store.ETS, second}, _}} ->
        first == second or
          (:ets.info(first, :id) != :undefined and :ets.info(first, :id) == :ets.info(second, :id))

      _ ->
        a == b
    end
  end

  def key(encoded), do: :crypto.hash(:sha256, encoded) |> Base.encode16(case: :lower)

  def phase({:sealed, _, expires}, now) when is_integer(expires) and now >= expires, do: :open
  def phase({phase, _, _}, _), do: phase
  def phase(marker, _) when marker in [:open, :closing, :sealed], do: marker

  def fence(_, :open), do: {:closing, new_token(), nil}
  def fence(marker, _), do: marker

  def fence_info(marker, phase), do: %{phase: phase, fence: token(marker)}

  def check_fence(marker, phase, token) do
    if phase in [:closing, :sealed] and token(marker) == token,
      do: :ok,
      else: {:error, :missing_fence}
  end

  defp token({_, token, _}), do: token
  defp token(_), do: nil

  defp new_token, do: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

  # The same token protects the drain, purge and eventual TTL. The TTL starts
  # separately once the remaining local stores have acknowledged their cleanup.
  def finish_marker(marker, _, _, :closing, _), do: marker

  def finish_marker(marker, nil, :deleted, :sealed, expiring?) do
    if phase(marker, 0) == :sealed, do: marker, else: seal(marker, :deleted, expiring?)
  end

  def finish_marker(marker, _, outcome, :sealed, expiring?), do: seal(marker, outcome, expiring?)

  defp seal(marker, :deleted, true), do: {:sealed, token(marker) || new_token(), :pending}

  defp seal(marker, _, _) do
    if token = token(marker), do: {:sealed, token, nil}, else: :sealed
  end

  def seal_token({:sealed, token, :pending}), do: token
  def seal_token(_), do: nil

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

  def read(nil, _, _), do: {:ok, nil}

  def read(bytes, {_, :session, _}, id), do: Storage.snapshot(bytes, :session, id)

  def read(bytes, {namespace, kind, id}, physical_id) do
    case Storage.checked_record(bytes, {namespace, :agent, id}) do
      {:ok, %Record.Checked{record: record} = checked} ->
        if record_kind(record) == kind, do: {:ok, checked}, else: {:error, :subject_kind_mismatch}

      {:error, :legacy_snapshot} when kind == :agent ->
        Storage.snapshot(bytes, :agent, physical_id)

      {:error, :legacy_snapshot} ->
        {:error, :subject_kind_mismatch}

      error ->
        error
    end
  end

  def read_inventory(bytes, key, id) do
    if is_binary(bytes) and byte_size(bytes) > Record.max_bytes() do
      {:error, :record_limit}
    else
      with {:ok, data} <- read(bytes, key, id),
           do: {:ok, ExAgent.Retention.Inventory.entries(data)}
    end
  end

  defp record_kind(%{"record_version" => 1}), do: :agent

  defp record_kind(%{"execution" => %{"progress" => %{"runtime" => %{"frame_version" => 11}}}}),
    do: :flow

  defp record_kind(_), do: :composition

  def check_kind(bytes, key, id) do
    case read(bytes, key, id) do
      {:error, :subject_kind_mismatch} = error -> error
      _ -> :ok
    end
  end

  def erasure(%Record.Checked{record: %{"execution" => execution}}), do: eligibility(execution)
  def erasure(_), do: {:deleted, :sealed}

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
