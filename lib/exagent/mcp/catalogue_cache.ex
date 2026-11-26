defmodule ExAgent.MCP.CatalogueCache do
  @moduledoc false

  alias ExAgent.Retention

  @max_bytes 1_048_576
  @max_entries 256

  defstruct identity: nil, revision: 0, snapshot: nil

  def observe(%{identity: identity} = cache, identity), do: cache
  def observe(cache, identity), do: %{invalidate(cache) | identity: identity}

  def invalidate(cache), do: %{cache | revision: make_ref(), snapshot: nil}

  def expire(%{snapshot: %{expires_at: expires}} = cache, now) when expires <= now,
    do: %{cache | snapshot: nil}

  def expire(cache, _now), do: cache

  def page_hint(%{"ttlMs" => ttl, "cacheScope" => scope} = result, revision)
      when not is_nil(revision) and is_integer(ttl) and ttl > 0 and
             scope in ["public", "private"] do
    if Map.get(result, "resultType", "complete") == "complete",
      do: {revision, scope, System.monotonic_time(:millisecond) + ttl}
  end

  def page_hint(_, _), do: nil

  # Only publish an entire validated traversal, under the first page's
  # identity and the earliest page expiry. A skipped page ends collection.
  def collect(:first, {revision, scope, expires_at} = hint, specs) do
    collect(
      %{
        revision: revision,
        scope: scope,
        expires_at: expires_at,
        bytes: 0,
        entries: 0,
        pages: []
      },
      hint,
      specs
    )
  end

  def collect(%{revision: revision, scope: scope} = candidate, {revision, scope, expires}, specs) do
    bytes = candidate.bytes + Retention.bytes({specs, expires})
    entries = candidate.entries + length(specs)

    if bytes <= @max_bytes and entries <= @max_entries do
      %{
        candidate
        | bytes: bytes,
          entries: entries,
          expires_at: min(expires, candidate.expires_at),
          pages: [specs | candidate.pages]
      }
    end
  end

  def collect(_, _, _), do: nil

  def remember(%{revision: revision} = cache, %{revision: revision} = candidate, now)
      when candidate.expires_at > now do
    snapshot = %{
      specs: Enum.concat(Enum.reverse(candidate.pages)),
      expires_at: candidate.expires_at
    }

    %{cache | snapshot: snapshot}
  end

  def remember(cache, _, _), do: cache
end
