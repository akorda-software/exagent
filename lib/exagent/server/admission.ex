defmodule ExAgent.Server.Admission do
  @moduledoc false
  alias ExAgent.{Options, Store}
  alias ExAgent.Continuation.Record

  @day 86_400_000
  @max_key_ttl 4_294_967_295
  # Durable Jobs notices expire a day after the expiry minted by new_id/1.
  @max_horizon @max_key_ttl + @day
  @max_entries 256
  @cancelled_revision 2
  @cancellation_reasons [:cancelled, :stopped, :superseded]
  @encoded_cancellation_reasons Enum.map(@cancellation_reasons, &Atom.to_string/1)
  @identity_fields ~w(fingerprint run_id request_id)

  def blank, do: %{"version" => 1, "floor" => 0, "entries" => %{}}
  def default_limit, do: @max_entries

  def new_key(ttl_ms) when is_integer(ttl_ms) and ttl_ms in 1..@max_key_ttl do
    {System.system_time(:millisecond) + ttl_ms,
     Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)}
  end

  def new_key(_),
    do:
      raise(
        ArgumentError,
        "Server.new_admission_key/1 expects an integer TTL in 1..#{@max_key_ttl} milliseconds"
      )

  def job_key(identity, timestamp) do
    {:ok, digest} = Record.digest(identity)
    {timestamp + @day, "job:" <> digest}
  end

  def request_id(key), do: "req_" <> key_id(key)

  # The key must remain recognizable across VM and library upgrades.
  defp key_id({expires, id}),
    do: :crypto.hash(:sha256, <<expires::64, id::binary>>) |> Base.encode16(case: :lower)

  def limit!(limit) do
    Options.check!(
      is_integer(limit) and limit in 1..@max_entries,
      "Server",
      :max_admission_receipts,
      "1..256 receipts"
    )

    limit
  end

  def validate_key!({expires, id}) do
    Options.check!(
      Record.timestamp?(expires) and Record.text?(id),
      "Server",
      :idempotency_key,
      "an {expiry_in_utc_milliseconds, client_id} pair"
    )
  end

  def validate_key!(_),
    do:
      Options.invalid!(
        "Server",
        :idempotency_key,
        "an {expiry_in_utc_milliseconds, client_id} pair"
      )

  # Idle-only submission replaces keyed chat. Keep its stored fingerprint
  # distinct from that of submissions that can queue.
  def fingerprint(:send_if_idle, prompt, opts), do: fingerprint(:chat, prompt, opts)

  def fingerprint(kind, prompt, opts) do
    input =
      opts
      |> Keyword.drop([:request_id, :idempotency_key, :timeout, :trace_context, :observability])
      |> Enum.sort()

    hash({1, kind, prompt, input})
  end

  defp hash(input) do
    :crypto.hash(:sha256, :erlang.term_to_binary(input, [:deterministic, {:minor_version, 2}]))
    |> Base.encode16(case: :lower)
  end

  def lookup(state, key), do: access(state, key, :lookup)

  def claim(state, opts) do
    access(state, opts[:idempotency_key], {:claim, identity(opts), state.max_admission_receipts})
  end

  def cancel(state, opts, reason) do
    {expires, _} = key = Keyword.fetch!(opts, :idempotency_key)
    action = {:cancel, identity(opts), reason}

    case access(state, key, action) do
      {{:error, :result_unconfirmed}, state} ->
        # An admitted row may have been read before a late commit. Only the
        # matching terminal or a confirmed expiry resolves this attempt.
        case lookup(state, key) do
          {{:ok, {:existing, row}} = reply, state} ->
            if valid_reply?(:existing, row, action, expires),
              do: {reply, state},
              else: {unknown(action), state}

          {{:error, :idempotency_expired} = error, state} ->
            {error, state}

          {_, state} ->
            {unknown(action), state}
        end

      result ->
        result
    end
  end

  defp identity(opts) do
    {digest, run_id} = Keyword.fetch!(opts, :admission_intent)

    %{
      "fingerprint" => digest,
      "run_id" => run_id,
      "request_id" => :binary.copy(opts[:request_id])
    }
  end

  def receipt(state, %{"cancellation" => %{"reason" => reason, "revision" => revision}} = row) do
    %{
      run_id: row["run_id"],
      request_id: row["request_id"],
      namespace: state.namespace,
      status: :cancelled_before_start,
      reason: String.to_existing_atom(reason),
      persistence: %{
        mode: if(state.continuation_config, do: :atomic, else: :disabled),
        status: :confirmed,
        revision: revision,
        error: nil
      }
    }
  end

  def receipt(_state, row), do: admitted(row["run_id"], row["request_id"])

  def admitted(run_id, request_id),
    do: %{run_id: run_id, request_id: request_id, status: :admitted}

  defp access(%{continuation_config: nil} = state, {expires, _} = key, action) do
    {reply, journal} =
      apply_action(
        state.admissions,
        {expires, key_id(key)},
        action,
        System.system_time(:millisecond)
      )

    {reply, %{state | admissions: journal}}
  end

  defp access(state, {expires, _} = key, action) do
    %Store.Scope{store: {mod, config}, namespace: namespace} = state.store

    if function_exported?(mod, :turn_admission, 4) do
      stored =
        Store.protect(
          fn ->
            mod.turn_admission(
              config,
              {namespace, state.agent_id},
              {expires, key_id(key)},
              action
            )
          end,
          :load
        )

      {store_reply(stored, action, expires), state}
    else
      {{:error, {:unsupported, :turn_admission}}, state}
    end
  end

  defp store_reply({:ok, {status, row}} = reply, action, expires) do
    if valid_reply?(status, row, action, expires), do: reply, else: unknown(action)
  end

  defp store_reply({:error, reason} = error, _, _)
       when reason in [
              :not_found,
              :idempotency_expired,
              :idempotency_expiry_out_of_range,
              :idempotency_conflict,
              :receipt_limit,
              :invalid_record
            ],
       do: error

  defp store_reply(_, action, _), do: unknown(action)
  defp unknown(:lookup), do: {:error, :unavailable}
  defp unknown({:cancel, _, _}), do: {:error, :result_unconfirmed}

  defp unknown({:claim, %{"request_id" => id}, _}),
    do: {:error, {:delivery_unconfirmed, id}}

  defp valid_reply?(:existing, row, :lookup, expires),
    do: valid_row?(row) and row["expires"] == expires

  defp valid_reply?(:existing, %{"cancellation" => _} = row, {:cancel, candidate, _}, expires),
    do: valid_row?(row) and matches?(row, candidate, expires)

  defp valid_reply?(status, row, {:claim, candidate, _}, expires)
       when status in [:existing, :new] do
    valid_row?(row) and row["expires"] == expires and
      row["fingerprint"] == candidate["fingerprint"] and
      (status == :existing or row === Map.put(candidate, "expires", expires))
  end

  defp valid_reply?(_, _, _, _), do: false

  # The floor survives reclamation even when a host clock moves backwards.
  # Only the fresh claimant receives authority to dispatch the reserved run.
  def apply_action(journal, {expires, key}, action, now) do
    floor = max(now, journal["floor"])

    cond do
      not (Record.timestamp?(expires) and digest?(key) and valid_action?(action)) ->
        {{:error, :invalid_command}, journal}

      expires <= floor ->
        {{:error, :idempotency_expired}, prune(journal, floor)}

      true ->
        case {journal["entries"][key], action} do
          {nil, :lookup} ->
            {{:error, :not_found}, journal}

          {row, :lookup} ->
            {{:ok, {:existing, row}}, journal}

          {nil, {:claim, _, _}} when expires > now + @max_horizon ->
            {{:error, :idempotency_expiry_out_of_range}, journal}

          {nil, {:claim, candidate, limit}} ->
            insert(journal, floor, key, expires, candidate, limit)

          {%{"fingerprint" => fp} = row, {:claim, %{"fingerprint" => fp}, _}} ->
            {{:ok, {:existing, row}}, journal}

          {row, {:cancel, expected, reason}} ->
            cancel_row(journal, floor, {expires, key}, row, expected, reason)

          _ ->
            {{:error, :idempotency_conflict}, journal}
        end
    end
  end

  def apply_action(journal, _, _, _), do: {{:error, :invalid_command}, journal}

  defp valid_action?(:lookup), do: true

  defp valid_action?({:claim, %{} = candidate, limit}) when limit in 1..@max_entries,
    do: valid_identity?(candidate)

  defp valid_action?({:cancel, %{} = candidate, reason}) when reason in @cancellation_reasons,
    do: valid_identity?(candidate)

  defp valid_action?(_), do: false

  defp valid_identity?(candidate),
    do: map_size(candidate) == 3 and valid_admitted_row?(Map.put(candidate, "expires", 0))

  defp matches?(row, expected, expires),
    do: row["expires"] == expires and Map.take(row, @identity_fields) === expected

  defp cancel_row(journal, _floor, _key, nil, _expected, _reason),
    do: {{:error, :not_found}, journal}

  defp cancel_row(journal, floor, {expires, key}, row, expected, reason) do
    cond do
      not matches?(row, expected, expires) ->
        {{:error, :idempotency_conflict}, journal}

      Map.has_key?(row, "cancellation") ->
        {{:ok, {:existing, row}}, journal}

      true ->
        result = %{"reason" => Atom.to_string(reason), "revision" => @cancelled_revision}
        row = Map.put(row, "cancellation", result)
        journal = prune(journal, floor)
        next = %{journal | "version" => 2, "entries" => Map.put(journal["entries"], key, row)}
        {{:ok, {:existing, row}}, next}
    end
  end

  defp insert(journal, floor, key, expires, candidate, limit) do
    pruned = prune(journal, floor)
    live = pruned["entries"]

    if map_size(live) < limit do
      row = Map.put(candidate, "expires", expires)
      {{:ok, {:new, row}}, %{pruned | "entries" => Map.put(live, key, row)}}
    else
      {{:error, :receipt_limit}, journal}
    end
  end

  defp prune(%{"floor" => floor} = journal, floor), do: journal

  defp prune(journal, floor) do
    live = Map.reject(journal["entries"], fn {_, row} -> row["expires"] <= floor end)
    %{journal | "floor" => floor, "entries" => live}
  end

  def encode(journal, scope), do: Jason.encode!(Map.put(journal, "conversation", scope))

  def decode(bytes, scope) when is_binary(bytes) and byte_size(bytes) <= 1_048_576 do
    with {:ok, ordered} <- ExAgent.Tool.JSON.decode_ordered(bytes),
         {:ok,
          %{
            "conversation" => ^scope,
            "version" => version,
            "floor" => floor,
            "entries" => entries
          } =
            journal} <- ExAgent.Tool.JSON.unique_value(ordered),
         true <-
           version in [1, 2] and map_size(journal) == 4 and Record.timestamp?(floor) and
             is_map(entries) and
             map_size(entries) <= @max_entries,
         true <-
           Enum.all?(entries, fn {key, row} ->
             digest?(key) and valid_stored_row?(version, row) and row["expires"] > floor
           end) do
      {:ok, Map.delete(journal, "conversation")}
    else
      _ -> {:error, :invalid_record}
    end
  end

  def decode(_, _), do: {:error, :invalid_record}

  defp valid_stored_row?(1, row), do: valid_admitted_row?(row)
  defp valid_stored_row?(2, row), do: valid_row?(row)

  defp valid_row?(
         %{"cancellation" => %{"reason" => reason, "revision" => @cancelled_revision} = result} =
           row
       ) do
    map_size(result) == 2 and reason in @encoded_cancellation_reasons and
      valid_admitted_row?(Map.delete(row, "cancellation"))
  end

  defp valid_row?(row), do: valid_admitted_row?(row)

  defp valid_admitted_row?(
         %{
           "fingerprint" => fingerprint,
           "run_id" => run,
           "request_id" => request,
           "expires" => expires
         } = row
       ),
       do:
         map_size(row) == 4 and digest?(fingerprint) and Record.text?(run) and
           Record.text?(request) and Record.timestamp?(expires)

  defp valid_admitted_row?(_), do: false

  defp digest?(value),
    do: is_binary(value) and byte_size(value) == 64 and String.match?(value, ~r/\A[0-9a-f]{64}\z/)
end
