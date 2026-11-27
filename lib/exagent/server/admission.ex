defmodule ExAgent.Server.Admission do
  @moduledoc false
  alias ExAgent.{Options, Store}
  alias ExAgent.Continuation.Record

  @day 86_400_000
  @max_key_ttl 4_294_967_295
  # 8 bytes of expiry plus at most 512 bytes of UTF-8 ID in unpadded Base64.
  @max_encoded_key 694
  # Durable Jobs notices expire a day after the expiry minted by new_id/1.
  @max_horizon @max_key_ttl + @day
  @max_entries 256
  @max_principal_approvals 256
  @max_endpoint_approvals 1_024
  @approval_principal_prefix "mcp-principal:"
  @cancelled_revision 2
  @cancellation_reasons [:cancelled, :stopped, :superseded]
  @encoded_cancellation_reasons Enum.map(@cancellation_reasons, &Atom.to_string/1)
  @identity_fields ~w(fingerprint run_id request_id)
  @encoded_limit 1_048_576
  @watermark_prefix ~s({"version":3,)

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

  def encode_key(key) do
    validate_key!(key)
    {expires, id} = key
    "ak1_" <> Base.url_encode64(<<expires::64, id::binary>>, padding: false)
  end

  def decode_key("ak1_" <> encoded) when byte_size(encoded) <= @max_encoded_key do
    with {:ok, <<expires::64, id::binary>> = bytes} <- Base.url_decode64(encoded, padding: false),
         true <- valid_key?(expires, id),
         ^encoded <- Base.url_encode64(bytes, padding: false) do
      {:ok, {expires, id}}
    else
      _ -> {:error, :invalid_admission_key}
    end
  end

  def decode_key(_), do: {:error, :invalid_admission_key}

  def validate_key!({expires, id}) do
    Options.check!(
      valid_key?(expires, id),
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

  defp valid_key?(expires, id), do: Record.timestamp?(expires) and Record.text?(id)

  # Idle-only submission replaces keyed chat. Keep its stored fingerprint
  # distinct from that of submissions that can queue.
  def fingerprint(kind, %ExAgent.Message.Part.JobNotice{follow_up: nil} = prompt, opts),
    do: fingerprint(kind, Map.delete(prompt, :follow_up), opts)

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

  # Approvals use the same bounded, expiring CAS as keyed turns. A receipt that
  # already exists never grants authority to dispatch.
  def claim_once(store, id, key, fingerprint, principal) do
    request = request_id(key)

    # An approval has no run. Use its authenticated principal's MAC as a
    # synthetic run ID and keep the receipt key and fingerprint compatible.
    identity = %{
      "fingerprint" => fingerprint,
      "run_id" => @approval_principal_prefix <> principal,
      "request_id" => request
    }

    case durable_access(store, id, key, {:claim, identity, :approval}) do
      {:ok, {:new, _}} -> :ok
      {:ok, {:existing, _}} -> {:error, :already_used}
      {:error, _} = error -> error
    end
  end

  def approval_group({:claim, %{"run_id" => group}, :approval}), do: group
  def approval_group(_), do: nil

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

  defp access(state, key, action),
    do: {durable_access(state.store, state.agent_id, key, action), state}

  defp durable_access(%Store.Scope{} = store, id, {expires, _} = key, action) do
    %Store.Scope{store: {mod, config}, namespace: namespace} = store

    if function_exported?(mod, :turn_admission, 4) do
      stored =
        Store.protect(
          fn ->
            mod.turn_admission(
              config,
              {namespace, id},
              {expires, key_id(key)},
              action
            )
          end,
          :load
        )

      store_reply(stored, action, expires)
    else
      {:error, {:unsupported, :turn_admission}}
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
              :subject_erased,
              :invalid_record
            ],
       do: error

  defp store_reply({:error, {:store_migration_required, 5}} = error, _, _), do: error

  defp store_reply({:error, {:receipt_limit, scope}} = error, {:claim, _, :approval}, _)
       when scope in [:principal, :endpoint],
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
  def apply_action(journal, {_, key} = request, action, now) do
    entries = journal["entries"]

    count_live = fn floor -> count_journal(entries, floor, approval_group(action)) end

    case evaluate(request, action, now, journal["floor"], entries[key], count_live) do
      {reply, :keep} ->
        {reply, journal}

      {reply, {:commit, floor, row}} ->
        next = prune(journal, floor)

        next =
          case row do
            %{"cancellation" => _} -> put_in(%{next | "version" => 2}, ["entries", key], row)
            %{} -> put_in(next, ["entries", key], row)
            nil -> next
          end

        {reply, next}
    end
  end

  def apply_action(journal, _, _, _), do: {{:error, :invalid_command}, journal}

  defp count_journal(entries, floor, nil),
    do: {:ok, Enum.count(entries, fn {_, row} -> row["expires"] > floor end)}

  defp count_journal(entries, floor, group) do
    live = Enum.filter(entries, fn {_, row} -> row["expires"] > floor end)
    {:ok, {length(live), Enum.count(live, fn {_, row} -> row["run_id"] == group end)}}
  end

  def valid_request?({expires, key}, action),
    do: Record.timestamp?(expires) and digest?(key) and valid_action?(action)

  def valid_request?(_, _), do: false

  # Indexed stores supply only the matching row. Capacity is queried only for a
  # fresh claim, under the same write boundary as the watermark and the row.
  def evaluate({expires, _} = request, action, now, watermark, row, count_live) do
    floor = max(now, watermark)

    cond do
      not valid_request?(request, action) ->
        {{:error, :invalid_command}, :keep}

      expires <= floor ->
        change = if floor == watermark, do: :keep, else: {:commit, floor, nil}
        {{:error, :idempotency_expired}, change}

      true ->
        case {row, action} do
          {nil, :lookup} ->
            {{:error, :not_found}, :keep}

          {row, :lookup} ->
            {{:ok, {:existing, row}}, :keep}

          {nil, {:claim, _, _}} when expires > now + @max_horizon ->
            {{:error, :idempotency_expiry_out_of_range}, :keep}

          {nil, {:claim, candidate, limit}} ->
            case capacity(limit, count_live.(floor)) do
              :ok ->
                row = Map.put(candidate, "expires", expires)
                {{:ok, {:new, row}}, {:commit, floor, row}}

              {:error, _} = error ->
                {error, :keep}
            end

          {%{"fingerprint" => fp} = row, {:claim, %{"fingerprint" => fp}, _}} ->
            {{:ok, {:existing, row}}, :keep}

          {row, {:cancel, expected, reason}} ->
            cancel_row(row, expires, expected, reason, floor)

          _ ->
            {{:error, :idempotency_conflict}, :keep}
        end
    end
  end

  defp capacity(_, {:error, _} = error), do: error

  defp capacity(:approval, {:ok, {total, principal}}) do
    cond do
      principal >= @max_principal_approvals -> {:error, {:receipt_limit, :principal}}
      total >= @max_endpoint_approvals -> {:error, {:receipt_limit, :endpoint}}
      true -> :ok
    end
  end

  defp capacity(limit, {:ok, count}) when is_integer(limit),
    do: if(count < limit, do: :ok, else: {:error, :receipt_limit})

  defp valid_action?(:lookup), do: true

  defp valid_action?({:claim, %{} = candidate, limit}) when limit in 1..@max_entries,
    do: valid_identity?(candidate)

  defp valid_action?(
         {:claim, %{"run_id" => @approval_principal_prefix <> mac} = candidate, :approval}
       )
       when byte_size(mac) == 43,
       do: valid_identity?(candidate)

  defp valid_action?({:cancel, %{} = candidate, reason}) when reason in @cancellation_reasons,
    do: valid_identity?(candidate)

  defp valid_action?(_), do: false

  defp valid_identity?(candidate),
    do: map_size(candidate) == 3 and valid_admitted_row?(Map.put(candidate, "expires", 0))

  defp matches?(row, expected, expires),
    do: row["expires"] == expires and Map.take(row, @identity_fields) === expected

  defp cancel_row(nil, _, _, _, _), do: {{:error, :not_found}, :keep}

  defp cancel_row(row, expires, expected, reason, floor) do
    cond do
      not matches?(row, expected, expires) ->
        {{:error, :idempotency_conflict}, :keep}

      Map.has_key?(row, "cancellation") ->
        {{:ok, {:existing, row}}, :keep}

      true ->
        result = %{"reason" => Atom.to_string(reason), "revision" => @cancelled_revision}
        row = Map.put(row, "cancellation", result)
        {{:ok, {:existing, row}}, {:commit, floor, row}}
    end
  end

  defp prune(%{"floor" => floor} = journal, floor), do: journal

  defp prune(journal, floor) do
    live = Map.reject(journal["entries"], fn {_, row} -> row["expires"] <= floor end)
    %{journal | "floor" => floor, "entries" => live}
  end

  def encode(journal, scope), do: Jason.encode!(Map.put(journal, "conversation", scope))

  def watermark_prefix, do: @watermark_prefix

  def encode_watermark(floor, scope) do
    <<"{", rest::binary>> = Jason.encode!(%{"conversation" => scope, "floor" => floor})
    @watermark_prefix <> rest
  end

  def decode_state(nil, _), do: {:ok, {:indexed, 0}}

  def decode_state(bytes, scope) when is_binary(bytes) and byte_size(bytes) <= @encoded_limit do
    with {:ok, ordered} <- ExAgent.Tool.JSON.decode_ordered(bytes),
         {:ok, %{"conversation" => ^scope, "floor" => floor} = data} <-
           ExAgent.Tool.JSON.unique_value(ordered),
         true <- Record.timestamp?(floor) do
      decode_layout(data, floor)
    else
      _ -> {:error, :invalid_record}
    end
  end

  def decode_state(_, _), do: {:error, :invalid_record}

  defp decode_layout(%{"version" => 3} = header, floor) when map_size(header) == 3,
    do: {:ok, {:indexed, floor}}

  defp decode_layout(%{"version" => version, "entries" => entries} = journal, floor)
       when version in [1, 2] and map_size(journal) == 4 and is_map(entries) and
              map_size(entries) <= @max_entries do
    if Enum.all?(entries, fn {key, row} ->
         digest?(key) and valid_stored_row?(version, row) and row["expires"] > floor
       end) do
      {:ok, {:legacy, Map.delete(journal, "conversation")}}
    else
      {:error, :invalid_record}
    end
  end

  defp decode_layout(_, _), do: {:error, :invalid_record}

  def decode_receipt(nil, nil), do: {:ok, nil}

  def decode_receipt(bytes, expires)
      when is_binary(bytes) and byte_size(bytes) <= @encoded_limit do
    with {:ok, ordered} <- ExAgent.Tool.JSON.decode_ordered(bytes),
         {:ok, row} <- ExAgent.Tool.JSON.unique_value(ordered) do
      validate_receipt(row, expires)
    else
      _ -> {:error, :invalid_record}
    end
  end

  def decode_receipt(_, _), do: {:error, :invalid_record}

  def validate_receipt(row, expires) do
    if valid_row?(row) and row["expires"] === expires,
      do: {:ok, row},
      else: {:error, :invalid_record}
  end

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
