defmodule ExAgent.Test.ClusterChaos.History do
  @moduledoc false

  alias ExAgent.Message.Usage
  alias ExAgent.Retention.Subject
  alias ExAgent.RuntimeIdentity
  alias ExAgent.Store.Postgres.Segments
  alias ExAgent.Test.ClusterChaos.Repo

  @table "exagent_snapshots"

  def install! do
    Repo.query!("""
    CREATE TABLE chaos_history (
      seq bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
      entry jsonb NOT NULL
    )
    """)

    # These observations roll back with the transaction being observed. Read
    # the segmented body as well as inline rows so both paths audit the same
    # revision and authority fields, including revisions between API replies.
    Repo.query!("""
    CREATE FUNCTION record_chaos_write() RETURNS trigger LANGUAGE plpgsql AS $$
    DECLARE
      subject text;
      body jsonb;
      authority jsonb;
      revision jsonb;
      operation text;
      timers jsonb;
    BEGIN
      IF starts_with(NEW.key, 'retention_subject:') THEN
        INSERT INTO chaos_history (entry) VALUES (
          jsonb_build_object('kind', 'tombstone', 'key', NEW.key, 'phase',
            CASE WHEN starts_with(NEW.data, 'sealed:') OR starts_with(NEW.data, 'sealed_pending:')
                   OR starts_with(NEW.data, 'sealed_until:') THEN 'sealed'
                 WHEN starts_with(NEW.data, 'closing:') THEN 'closing'
                 ELSE NEW.data END)
        );
        RETURN NEW;
      ELSIF starts_with(NEW.key, 'agent:') THEN
        subject := NEW.key;
        -- Creation inserts a provisional root before setting the final
        -- header in the same transaction. Only that last write is a revision.
        IF NEW.continuation_header IS NOT NULL THEN
          SELECT (#{Segments.projection(@table, "NEW")})::jsonb INTO STRICT body;
          revision := body->'revision';
          SELECT entry.value->>'operation' INTO operation
          FROM jsonb_each(body->'receipts') AS entry
          WHERE entry.value->'revision' = revision;
          IF body #>> '{execution,state}' = 'pending' THEN
            SELECT jsonb_object_agg(entry.key, entry.value #> '{outcome,data,wake_at}') INTO timers
            FROM jsonb_each(body #> '{execution,effects}') AS entry
            WHERE entry.value #>> '{outcome,data,kind}' = 'timer'
              AND entry.value #>> '{outcome,status}' = 'deferred';
          END IF;
          IF body #>> '{execution,state}' = 'claimed' THEN
            authority := body->'execution';
          END IF;
        END IF;
      ELSIF starts_with(NEW.key, 'continuation_lease:agent:') THEN
        subject := substr(NEW.key, length('continuation_lease:') + 1);
        body := NEW.data::jsonb;
        authority := body;
        SELECT continuation_header::jsonb->3 INTO STRICT revision
        FROM #{@table} WHERE key = subject;
      ELSIF NEW.segment_parent IS NOT NULL THEN
        subject := NEW.segment_parent;
      ELSIF NEW.admission_scope IS NOT NULL OR starts_with(NEW.key, 'admission:') THEN
        subject := 'agent:' || substr(coalesce(NEW.admission_scope, NEW.key), length('admission:') + 1);
      ELSE
        RETURN NEW;
      END IF;

      INSERT INTO chaos_history (entry) VALUES (jsonb_build_object(
        'kind', 'store_write', 'key', NEW.key, 'subject', subject,
        'record_id', body->'record_id', 'revision', revision,
        'operation', operation, 'state', body #>> '{execution,state}',
        'store_time', body->'updated_at', 'timers', coalesce(timers, '{}'::jsonb),
        'segmented', NEW.segment_refs IS NOT NULL,
        'epoch', CASE WHEN authority IS NOT NULL THEN
          jsonb_build_array(authority->'owner_id', authority->'attempt_id', authority->'fence')
        END
      ));
      RETURN NEW;
    END
    $$
    """)

    Repo.query!("""
    CREATE TRIGGER record_chaos_write AFTER INSERT OR UPDATE ON #{@table}
    FOR EACH ROW EXECUTE FUNCTION record_chaos_write()
    """)
  end

  def subject(namespace, id) do
    {:ok, encoded} = RuntimeIdentity.key(namespace, :agent, id)
    "agent:" <> encoded
  end

  def record(kind, fields) do
    entry = fields |> Map.put(:kind, kind) |> Jason.encode!()

    %{rows: [[seq]]} =
      Repo.query!("INSERT INTO chaos_history (entry) VALUES ($1::text::jsonb) RETURNING seq", [
        entry
      ])

    seq
  end

  def cursor do
    %{rows: [[seq]]} = Repo.query!("SELECT coalesce(max(seq), 0) FROM chaos_history")
    seq
  end

  def events(after_seq) do
    Repo.query!("SELECT seq, entry FROM chaos_history WHERE seq > $1 ORDER BY seq", [after_seq])
    |> Map.fetch!(:rows)
    |> Enum.map(fn [seq, entry] -> Map.put(entry, "seq", seq) end)
  end

  def revisions(record_id) do
    Repo.query!(
      """
      SELECT (entry->>'revision')::bigint FROM chaos_history
      WHERE entry->>'kind' = 'store_write' AND entry->>'record_id' = $1
        AND entry->>'key' = entry->>'subject'
      ORDER BY seq
      """,
      [record_id]
    ).rows
    |> List.flatten()
  end

  def save!(events, seed) do
    dir = System.get_env("EXAGENT_CHAOS_HISTORY_DIR", ".exagent-local/chaos-history")
    File.mkdir_p!(dir)
    nonce = Base.url_encode64(:crypto.strong_rand_bytes(6), padding: false)
    path = Path.join(dir, "seed-#{seed}-#{nonce}.jsonl")

    File.open!(path, [:write, :exclusive], fn file ->
      Enum.each(events, &IO.binwrite(file, [Jason.encode!(&1), "\n"]))
    end)

    IO.puts("Cluster chaos history: #{path}")
  end

  def call(operation, peer, details, fun) do
    invocation = record(:call, %{operation: operation, peer: peer, details: details})

    try do
      reply = fun.()
      record(:ack, Map.merge(acknowledgement(reply), %{call: invocation}))
      reply
    catch
      kind, reason ->
        record(:ack, %{call: invocation, status: kind, reply: describe(reason)})
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  def describe(value), do: inspect(value, limit: 24, printable_limit: 200, charlists: :as_lists)

  defp acknowledgement(:ok), do: %{status: :ok, reply: ":ok"}

  defp acknowledgement({:ok, value} = reply) do
    ack = %{status: :ok, reply: describe(reply)}

    case value do
      %{usage_status: status, usage: usage} ->
        Map.put(ack, :usage, %{status: status, measurement: usage})

      _ ->
        ack
    end
  end

  defp acknowledgement({:error, reason}), do: %{status: :error, reply: describe(reason)}
  defp acknowledgement({:deny, reason}), do: %{status: :deny, reply: describe(reason)}
  defp acknowledgement(value), do: %{status: :returned, reply: describe(value)}

  def verify(events) do
    calls = Map.new(for %{"kind" => "call", "seq" => seq} = call <- events, do: {seq, call})

    with :ok <- unique_effects(events),
         :ok <- monotone_revisions(events),
         :ok <- exclusive_authority(events, calls),
         :ok <- writes_before_seal(events),
         :ok <- timer_history(events),
         :ok <- unknown_usage(events, calls) do
      :ok
    end
  end

  defp unique_effects(events) do
    writes =
      for %{"kind" => "effect", "stage" => stage} = event <- events,
          stage in ["write", "timer"],
          do: event

    case Enum.find(writes, &(not is_binary(&1["effect_key"]) or &1["effect_key"] == "")) do
      nil ->
        writes
        |> Enum.group_by(& &1["effect_key"])
        |> reject_group(:duplicate_effect, &(length(&1) > 1))

      event ->
        {:error, {:missing_effect_key, event}}
    end
  end

  defp monotone_revisions(events) do
    revisions =
      for %{"kind" => "store_write", "subject" => key, "key" => key, "record_id" => lifetime} =
            event <- events,
          is_binary(lifetime),
          do: event

    revisions
    |> Enum.group_by(&{&1["subject"], &1["record_id"]})
    |> reject_group(:nonmonotone_revision, fn writes ->
      trail = Enum.map(writes, & &1["revision"])

      Enum.any?(trail, &(not is_integer(&1))) or
        Enum.any?(Enum.chunk_every(trail, 2, 1, :discard), fn [left, right] -> left >= right end)
    end)
  end

  defp exclusive_authority(events, calls) do
    persisted = Enum.filter(events, &(&1["kind"] == "store_write" and is_list(&1["epoch"])))

    accepted =
      for %{"kind" => "ack", "status" => "ok", "call" => seq} = ack <- events,
          %{"operation" => "authority_probe", "details" => details} <- [calls[seq]] do
        Map.put(details, "seq", ack["seq"])
      end

    # A different epoch may take over at a later revision. A stale writer
    # must never obtain a lease on the same revision as its replacement.
    authority = persisted ++ accepted

    with :ok <-
           authority
           |> Enum.group_by(&{&1["subject"], &1["record_id"], &1["revision"]})
           |> reject_group(:multiple_owners, &distinct_epochs?/1) do
      authority
      |> Enum.group_by(&{&1["subject"], &1["record_id"], List.last(&1["epoch"])})
      |> reject_group(:multiple_owners, &distinct_epochs?/1)
    end
  end

  defp distinct_epochs?(events),
    do: events |> Enum.map(& &1["epoch"]) |> Enum.uniq() |> length() > 1

  defp writes_before_seal(events) do
    seals =
      for %{"kind" => "tombstone", "phase" => "sealed", "key" => key, "seq" => seq} <- events,
          reduce: %{} do
        found -> Map.put_new(found, key, seq)
      end

    bad =
      Enum.find(events, fn
        %{"kind" => "store_write"} = event -> after_seal?(event, seals)
        %{"kind" => "effect", "stage" => "write"} = event -> after_seal?(event, seals)
        _ -> false
      end)

    if bad, do: {:error, {:write_after_seal, bad}}, else: :ok
  end

  defp after_seal?(%{"subject" => "agent:" <> id, "seq" => seq}, seals) do
    case Map.fetch(seals, "retention_subject:" <> Subject.key(id)) do
      {:ok, seal} -> seq > seal
      :error -> false
    end
  end

  defp timer_history(events) do
    roots =
      for %{"kind" => "store_write", "subject" => key, "key" => key, "record_id" => lifetime} =
            event <- events,
          is_binary(lifetime),
          do: event

    pairs =
      roots
      |> Enum.group_by(&{&1["subject"], &1["record_id"]})
      |> Enum.flat_map(fn {lifetime, writes} ->
        for {previous, %{"operation" => op} = next} <- Enum.zip([nil | writes], writes),
            op in ["wake_timer", "supply_result"],
            do: {lifetime, previous, next}
      end)

    deliveries = Enum.filter(events, &(&1["kind"] == "timer_delivery"))

    with {:ok, {_, commits}} <-
           Enum.reduce_while(pairs, {:ok, {MapSet.new(), %{}}}, &timer_commit/2),
         :ok <-
           deliveries
           |> Enum.group_by(&timer_revision/1)
           |> reject_group(:duplicate_timer_delivery, &(length(&1) > 1)) do
      case Enum.find(deliveries, fn delivery ->
             case commits[timer_revision(delivery)] do
               nil -> true
               seq -> seq >= delivery["seq"]
             end
           end) do
        nil -> :ok
        delivery -> {:error, {:unconfirmed_timer_delivery, delivery}}
      end
    end
  end

  defp timer_commit({lifetime, previous, next}, {:ok, {seen, commits}} = acc) do
    before = (previous && previous["timers"]) || %{}
    remaining = next["timers"] || %{}
    removed = Map.drop(before, Map.keys(remaining))
    operation = next["operation"]

    case Map.to_list(removed) do
      [] when operation == "supply_result" ->
        {:cont, acc}

      [{id, at}] when is_integer(at) ->
        time = next["store_time"]
        effect = {lifetime, id}
        timely? = is_integer(time) and time >= at == (operation == "wake_timer")

        if timely? and Map.delete(before, id) == remaining and not MapSet.member?(seen, effect) do
          commits =
            if operation == "wake_timer" and next["state"] == "ready",
              do: Map.put(commits, timer_revision(next), next["seq"]),
              else: commits

          {:cont, {:ok, {MapSet.put(seen, effect), commits}}}
        else
          {:halt, {:error, {:invalid_timer_commit, next}}}
        end

      _ ->
        {:halt, {:error, {:invalid_timer_commit, next}}}
    end
  end

  defp timer_revision(event), do: {event["subject"], event["record_id"], event["revision"]}

  defp unknown_usage(events, calls) do
    bad =
      Enum.find(events, fn
        %{"kind" => "ack", "status" => "ok", "call" => seq} = ack ->
          (get_in(calls, [seq, "details", "usage"]) == "unknown" or Map.has_key?(ack, "usage")) and
            not unknown?(ack["usage"])

        _ ->
          false
      end)

    if bad, do: {:error, {:unknown_usage, bad}}, else: :ok
  end

  defp unknown?(%{"status" => "unknown", "measurement" => nil}), do: true

  defp unknown?(%{"status" => "unknown", "measurement" => measurement})
       when is_map(measurement) do
    usage = %Usage{
      input_tokens: measurement["input_tokens"],
      output_tokens: measurement["output_tokens"],
      details: measurement["details"] || %{}
    }

    is_nil(usage.input_tokens) and is_nil(usage.output_tokens) and
      Usage.canonical_details(usage) == %{} and
      Enum.all?(get_in(measurement, ["accounting", "availability"]) || %{}, fn {_, value} ->
        value == "unavailable"
      end) and
      Enum.all?(measurement["units"] || %{}, fn {_, unit} ->
        is_nil(unit["value"]) and unit["availability"] == "unavailable"
      end) and
      is_nil(get_in(measurement, ["accounting", "cost", "cents"])) and
      is_nil(get_in(measurement, ["accounting", "cost", "subtotal_cents"]))
  end

  defp unknown?(_), do: false

  defp reject_group(groups, invariant, bad?) do
    case Enum.find(groups, fn {_, entries} -> bad?.(entries) end) do
      nil -> :ok
      {key, entries} -> {:error, {invariant, key, entries}}
    end
  end
end
