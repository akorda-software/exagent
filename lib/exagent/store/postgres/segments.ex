defmodule ExAgent.Store.Postgres.Segments do
  @moduledoc false
  alias ExAgent.Store.Format

  # The reducer and snapshot codecs still see the complete, byte-exact JSON.
  # A root row owns immutable fragments of that JSON. The ordered references
  # and checksum belong to the same MVCC version as the root and its receipt.
  @object_starts [~S({"), ~S({\")]
  @encoded_array_start ~S("[{\")
  @data_fields [~S("data":"), ~S(\"data\":\")]
  @target_bytes 128
  @max_fragment_bytes 8192
  @inline_bytes 2048
  @manifest_tag ~s({"$exagent_pg_segments":)
  @manifest_prefix @manifest_tag <> "1,"

  defp manifest(<<@manifest_prefix, _::binary>>), do: :ok

  defp manifest(<<@manifest_tag, rest::binary>>) do
    case Integer.parse(binary_part(rest, 0, min(byte_size(rest), 12))) do
      {version, <<",", _::binary>>} when version > 1 ->
        Format.read_version(:segments, version, 1)

      _ ->
        {:error, :invalid_record}
    end
  end

  defp manifest(_), do: :inline

  def manifest?(bytes), do: manifest(bytes) == :ok

  def inline(bytes) do
    case manifest(bytes) do
      :inline -> {:ok, bytes}
      :ok -> :segmented
      {:error, _} = error -> error
    end
  end

  def fragmented?(bytes), do: byte_size(bytes) >= @inline_bytes

  def migration_sql(:up, table) do
    suffix = :crypto.hash(:sha256, table) |> Base.encode16(case: :lower) |> binary_part(0, 32)
    types = segment_types_sql("'#{table}'::regclass")

    [
      """
      DO $segments$
      BEGIN
        LOCK TABLE #{table} IN ACCESS EXCLUSIVE MODE;
        IF EXISTS (SELECT 1 FROM (#{types}) AS col WHERE col.actual <> col.expected) THEN
          RAISE EXCEPTION 'Store migration 3 requires segment_parent text, segment_refs bigint[] and segment_digest bytea'
            USING ERRCODE = 'datatype_mismatch';
        END IF;
        ALTER TABLE #{table}
          ADD COLUMN IF NOT EXISTS segment_parent text REFERENCES #{table}(key) ON DELETE CASCADE,
          ADD COLUMN IF NOT EXISTS segment_refs bigint[],
          ADD COLUMN IF NOT EXISTS segment_digest bytea CHECK (
            (segment_refs IS NULL AND segment_digest IS NULL
              AND (segment_parent IS NOT NULL OR NOT (#{manifest_sql("data")})))
            OR
            (segment_parent IS NULL AND segment_refs IS NOT NULL AND cardinality(segment_refs) > 0
              AND segment_digest IS NOT NULL AND octet_length(segment_digest) = 32 AND #{manifest_sql("data")})
          );
      END;
      $segments$
      """,
      """
      CREATE INDEX IF NOT EXISTS exagent_segment_parents_v3_#{suffix}
      ON #{table} (segment_parent) WHERE segment_parent IS NOT NULL
      """,
      """
      CREATE INDEX IF NOT EXISTS exagent_segment_roots_v3_#{suffix}
      ON #{table} (key) WHERE segment_parent IS NULL
      """
    ]
  end

  def migration_sql(:down, table) do
    [
      """
      DO $segments$
      BEGIN
        LOCK TABLE #{table} IN ACCESS EXCLUSIVE MODE;
        IF EXISTS (SELECT 1 FROM #{table}
                   WHERE segment_parent IS NOT NULL OR segment_refs IS NOT NULL OR segment_digest IS NOT NULL) THEN
          RAISE EXCEPTION 'Store migration 3 still holds snapshot data';
        END IF;
        ALTER TABLE #{table} DROP COLUMN segment_parent, DROP COLUMN segment_refs, DROP COLUMN segment_digest;
      END;
      $segments$
      """
    ]
  end

  def manifest_sql(column) do
    ~s|left(#{column}, #{byte_size(@manifest_prefix)}) COLLATE "C" = '#{@manifest_prefix}'|
  end

  def schema_readable?(repo, table) do
    sql = "SELECT segment_parent, segment_refs, segment_digest FROM #{table} LIMIT 0"
    types = segment_types_sql("$1::text::regclass")

    schema = """
    SELECT NOT EXISTS (
      SELECT 1 FROM (#{types}) AS col WHERE col.actual IS DISTINCT FROM col.expected
    ) AND EXISTS (
      SELECT 1 FROM pg_catalog.pg_constraint AS fk
      JOIN pg_catalog.pg_attribute AS col
        ON col.attrelid = fk.conrelid AND fk.conkey = ARRAY[col.attnum]
      JOIN pg_catalog.pg_attribute AS target
        ON target.attrelid = fk.confrelid AND fk.confkey = ARRAY[target.attnum]
      WHERE fk.conrelid = $1::text::regclass AND fk.confrelid = fk.conrelid
        AND fk.contype = 'f' AND fk.confdeltype = 'c' AND fk.convalidated
        AND col.attname = 'segment_parent' AND target.attname = 'key'
    )
    """

    match?({:ok, %{rows: []}}, query(repo, sql, [])) and
      match?({:ok, %{rows: [[true]]}}, query(repo, schema, [table]))
  end

  defp segment_types_sql(relation) do
    """
    SELECT col.atttypid AS actual, types.type AS expected
    FROM (VALUES
      ('segment_parent'::name, 'pg_catalog.text'::regtype),
      ('segment_refs'::name, 'pg_catalog.int8[]'::regtype),
      ('segment_digest'::name, 'pg_catalog.bytea'::regtype)
    ) AS types(name, type)
    LEFT JOIN pg_catalog.pg_attribute AS col ON col.attname = types.name
      AND col.attrelid = #{relation} AND col.attnum > 0 AND NOT col.attisdropped
    """
  end

  def projection(table, root) do
    """
    CASE WHEN #{root}.segment_refs IS NULL THEN #{root}.data
         ELSE (#{assemble(table, "#{root}.key", "#{root}.segment_refs", "")}) END
    """
  end

  def fields(table, root) do
    [
      projection(table, root),
      "CASE WHEN #{root}.segment_refs IS NOT NULL THEN left(#{root}.data, 64) END",
      "#{root}.segment_digest"
    ]
  end

  defp assemble(table, key, refs, extra) do
    """
    SELECT string_agg(part.data, '' ORDER BY ref.position) #{extra}
    FROM unnest(#{refs}) WITH ORDINALITY AS ref(id, position)
    JOIN #{table} AS part ON part.key = #{segment_key(key, "ref.id")}
                        AND part.segment_parent = #{key}
    """
  end

  defp segment_key(key, id) do
    # A snapshot ID may fit the root's B-tree entry with little room to spare.
    # Cap the child key without weakening the parent equality in each query.
    owner = """
    CASE WHEN octet_length(#{key}::text) <= 1024 THEN #{key}
         ELSE '@' || encode(pg_catalog.sha256(convert_to(#{key}, 'UTF8')), 'hex') END
    """

    "'segment:' || (#{owner}) || ':' || #{id}::text"
  end

  def load(repo, table, key) do
    sql = """
    SELECT #{Enum.join(fields(table, "root"), ", ")}
    FROM #{table} AS root WHERE root.key = $1 AND root.segment_parent IS NULL
    """

    case query(repo, sql, [key]) do
      {:ok, %{rows: [row]}} -> decode(row)
      {:ok, %{rows: []}} -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  # A locked SELECT can observe a more recent root than the statement's original
  # MVCC snapshot. Read the fragments in the next statement, while holding the
  # root lock. Unlocked loads use one statement for both.
  def lock(repo, table, key) do
    sql = """
    SELECT data, segment_refs, segment_digest FROM #{table}
    WHERE key = $1 AND segment_parent IS NULL FOR UPDATE
    """

    case query(repo, sql, [key]) do
      {:ok, %{rows: [[data, nil, nil]]}} ->
        with {:ok, bytes} <- decode([data, nil, nil]), do: {:ok, {bytes, nil}}

      {:ok, %{rows: [[head, refs, digest]]}} when is_list(refs) and is_binary(digest) ->
        hashes =
          ", array_agg(pg_catalog.sha256(convert_to(part.data, 'UTF8')) ORDER BY ref.position)"

        with :ok <- manifest(head),
             {:ok, %{rows: [[data, hashes]]}} <-
               query(repo, assemble(table, "$1", "$2::bigint[]", hashes), [key, refs]),
             {:ok, bytes} <- decode([data, head, digest]),
             true <- is_list(hashes) and length(hashes) == length(refs) do
          {:ok, {bytes, Enum.zip(hashes, refs)}}
        else
          {:error, _} = error -> error
          _ -> {:error, :invalid_record}
        end

      {:ok, %{rows: []}} ->
        {:ok, {nil, nil}}

      {:ok, _} ->
        {:error, :invalid_record}

      {:error, _} = error ->
        error
    end
  end

  def decode([bytes, nil, nil]) when is_binary(bytes) do
    case manifest(bytes) do
      :inline -> {:ok, bytes}
      {:error, _} = error -> error
      :ok -> {:error, :invalid_record}
    end
  end

  def decode([bytes, head, digest]) when is_binary(bytes) and is_binary(digest) do
    with :ok <- manifest(head),
         :inline <- manifest(bytes),
         true <- :crypto.hash(:sha256, bytes) == digest do
      {:ok, bytes}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_record}
    end
  end

  def decode(_), do: {:error, :invalid_record}

  def head({:record, version}), do: encode_head(%{"record_version" => version})

  def head({:snapshot, id, revision}) do
    # Schema v2 projects the snapshot header directly from the root row. The
    # reserved marker distinguishes the root from a portable snapshot.
    encode_head(%{"agent_id" => id, "revision" => revision, "version" => 0})
  end

  defp encode_head(fields) do
    <<"{", rest::binary>> = Jason.encode!(fields)
    @manifest_prefix <> rest
  end

  def replace(repo, table, key, previous, bytes, head, header, fragmented?) do
    prior_ids = MapSet.new(previous || [], &elem(&1, 1))

    {data, refs, digest, added, bodies} =
      if fragmented?,
        do: pack(bytes, head, previous || [], prior_ids),
        else: {bytes, nil, nil, [], []}

    removed = prior_ids |> MapSet.difference(MapSet.new(refs || [])) |> MapSet.to_list()
    params = [key, data, refs, digest, added, bodies, removed]

    {assignment, params} =
      if header, do: {", continuation_header = $8", params ++ [header]}, else: {"", params}

    # The root already exists and is locked by the caller. The sets are
    # disjoint, including when an identical fragment occurs more than once.
    sql = """
    WITH added AS (
      INSERT INTO #{table} (key, data, segment_parent)
      SELECT #{segment_key("$1", "fragment.id")}, fragment.body, $1
      FROM unnest($5::bigint[], $6::text[]) AS fragment(id, body)
      RETURNING key
    ), removed AS (
      DELETE FROM #{table} AS part USING unnest($7::bigint[]) AS fragment(id)
      WHERE part.key = #{segment_key("$1", "fragment.id")} AND part.segment_parent = $1
      RETURNING part.key
    )
    UPDATE #{table} SET data = $2, segment_refs = $3, segment_digest = $4, updated_at = clock_timestamp()#{assignment}
    WHERE key = $1 AND segment_parent IS NULL
      AND (SELECT count(*) FROM added) = cardinality($5)
      AND (SELECT count(*) FROM removed) = cardinality($7)
    RETURNING key
    """

    case query(repo, sql, params) do
      {:ok, %{rows: [[^key]]}} -> :ok
      {:ok, _} -> {:error, :conflict}
      {:error, _} = error -> error
    end
  end

  defp pack(bytes, head, previous, ids) do
    # A number names a fragment only within its root revision. Reuse of a
    # retired number in a later revision is hidden by the row lock and MVCC.
    {refs, _, _, added} =
      bytes
      |> fragments()
      |> Enum.reduce({[], Map.new(previous), Enum.max(ids, fn -> 0 end), []}, fn fragment,
                                                                                 {refs, seen,
                                                                                  last, added} ->
        digest = :crypto.hash(:sha256, fragment)

        case seen do
          %{^digest => id} ->
            {[id | refs], seen, last, added}

          _ ->
            id = last + 1
            {[id | refs], Map.put(seen, digest, id), id, [{id, fragment} | added]}
        end
      end)

    {ids, bodies} = Enum.unzip(added)
    {head, Enum.reverse(refs), :crypto.hash(:sha256, bytes), ids, bodies}
  end

  # JSON object boundaries let unchanged prefixes, ledger entries and receipts
  # keep their positions relative to the surrounding JSON edits. Base64 data
  # fields can share their bytes even when their parent object differs. These
  # anchors affect reuse only, and do not interpret or normalize stored values.
  defp fragments(bytes) do
    minimum = max(@target_bytes, div(byte_size(bytes), 1024))
    objects = :binary.compile_pattern(@object_starts)
    data = :binary.compile_pattern(@data_fields)
    cuts = array_cuts(bytes, objects, minimum, 0, [0])
    cuts = data_cuts(bytes, data, minimum, 0, cuts)
    cuts = Enum.sort(Enum.uniq([byte_size(bytes) | cuts]))

    cuts
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.flat_map(fn [start, stop] -> split(bytes, start, stop, []) end)
  end

  # Start a fresh run of object cuts inside JSON-encoded arrays, such as
  # message histories. Changes to the surrounding object can then reuse the
  # first message along with the rest of an unchanged history.
  defp array_cuts(bytes, pattern, minimum, start, cuts) do
    from = start + minimum

    case next_match(bytes, @encoded_array_start, from - 2) do
      {pos, _} ->
        anchor = pos + 2
        cuts = object_cuts(bytes, pattern, minimum, from, anchor, [anchor | cuts])
        array_cuts(bytes, pattern, minimum, anchor, cuts)

      :nomatch ->
        object_cuts(bytes, pattern, minimum, from, byte_size(bytes), cuts)
    end
  end

  defp object_cuts(bytes, pattern, minimum, from, stop, cuts) when from < stop do
    case :binary.match(bytes, pattern, scope: {from, stop - from}) do
      {pos, _} -> object_cuts(bytes, pattern, minimum, pos + minimum, stop, [pos | cuts])
      :nomatch -> cuts
    end
  end

  defp object_cuts(_bytes, _pattern, _minimum, _from, _stop, cuts), do: cuts

  defp data_cuts(bytes, pattern, minimum, from, cuts) do
    case next_match(bytes, pattern, from) do
      {pos, size} ->
        first = pos + size

        cuts =
          case next_match(bytes, ~S("), first) do
            {quote, 1} when quote - first >= minimum ->
              last = if :binary.at(bytes, quote - 1) == ?\\, do: quote - 1, else: quote
              [first, last | cuts]

            _ ->
              cuts
          end

        data_cuts(bytes, pattern, minimum, first, cuts)

      :nomatch ->
        cuts
    end
  end

  defp next_match(bytes, pattern, from) when from < byte_size(bytes),
    do: :binary.match(bytes, pattern, scope: {from, byte_size(bytes) - from})

  defp next_match(_bytes, _pattern, _from), do: :nomatch

  defp split(bytes, start, stop, acc) when stop - start <= @max_fragment_bytes,
    do: Enum.reverse([binary_part(bytes, start, stop - start) | acc])

  defp split(bytes, start, stop, acc) do
    next = utf8_boundary(bytes, start + @max_fragment_bytes)
    split(bytes, next, stop, [binary_part(bytes, start, next - start) | acc])
  end

  defp utf8_boundary(bytes, pos) do
    if :binary.at(bytes, pos) in 128..191, do: utf8_boundary(bytes, pos - 1), else: pos
  end

  defp query(repo, sql, args), do: repo.query(sql, args, log: false, telemetry_event: nil)
end
