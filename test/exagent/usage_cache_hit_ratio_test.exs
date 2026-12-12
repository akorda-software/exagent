defmodule ExAgent.UsageCacheHitRatioTest do
  use ExUnit.Case, async: true

  alias ExAgent.Message.Usage

  test "ratios use the same aliases and priority as the ledger" do
    for details <- [
          %{cached_tokens: 10, cache_creation_tokens: 15},
          %{"cached_input" => 10, "cache_creation" => 15},
          %{"cached_tokens" => 10, "cache_read_input_tokens" => 70, "cache_creation_tokens" => 15}
        ] do
      report = %{usage("exclusive_cache", 75, 0, 0) | details: details}
      assert Usage.cache_hit_ratio(report) == {:ok, 0.1}
    end
  end

  test "ratios use the reported inclusive or exclusive input denominator" do
    assert Usage.cache_hit_ratio(usage("inclusive", 100, 40, 10)) == {:ok, 0.4}
    assert Usage.cache_hit_ratio(usage("exclusive_cache", 50, 40, 10)) == {:ok, 0.4}
    assert Usage.cache_hit_ratio(usage("exclusive_cache", 60, 40, nil)) == {:ok, 0.4}
    assert Usage.cache_hit_ratio(usage("inclusive", 100, 0, nil)) == {:ok, 0.0}
    assert Usage.cache_hit_ratio(usage("exclusive_cache", 0, 10, 0)) == {:ok, 1.0}

    assert {:ok, 0.4} =
             Usage.cache_hit_ratio(
               Usage.normalized(%{
                 input_tokens: 100,
                 cached_tokens: 40,
                 input_includes_cached: true
               })
             )
  end

  test "unknown and invalid measurements fail closed" do
    for report <- [
          %Usage{input_tokens: 100, output_tokens: 0},
          usage("unknown", 100, 40, nil),
          usage("inclusive", nil, 40, nil),
          usage("inclusive", 100, nil, nil),
          usage("inclusive", 100, 101, nil),
          usage("inclusive", 0, 0, nil),
          usage("exclusive_cache", 0, 0, 0),
          usage("inclusive", -1, 0, nil),
          usage("exclusive_cache", 10, -1, 0),
          usage("exclusive_cache", 10, 1, -1),
          usage("exclusive_cache", 10, 1, false),
          usage("inclusive", 10, "4", nil),
          usage("inclusive", "100", 10, nil)
        ] do
      assert Usage.cache_hit_ratio(report) == :unknown
    end
  end

  test "aggregate input and cache reads require complete coverage" do
    complete =
      Usage.normalized(%{input_tokens: 1_000, cached_tokens: 900, input_includes_cached: true})

    assert Usage.cache_hit_ratio(complete) == {:ok, 0.9}

    for {reported, dimension} <- [
          {%{input_tokens: 1_000}, "cache_read"},
          {%{cached_tokens: 100}, "input"}
        ] do
      report = reported |> Map.put(:input_includes_cached, true) |> Usage.normalized()
      aggregate = Usage.sum([complete, report])

      assert aggregate.accounting["availability"][dimension] == "partial"
      assert Usage.cache_hit_ratio(aggregate) == :unknown
    end

    assert Usage.cache_hit_ratio(Usage.partial(complete)) == :unknown

    for dimension <- ["input", "cache_read"] do
      unavailable = put_in(complete.accounting["availability"][dimension], "unavailable")
      missing = update_in(complete.accounting["availability"], &Map.delete(&1, dimension))

      assert Usage.cache_hit_ratio(unavailable) == :unknown
      assert Usage.cache_hit_ratio(missing) == :unknown
    end
  end

  test "cache creation coverage is required when its count contributes to the denominator" do
    reported = %{input_tokens: 50, cached_tokens: 40, cache_creation_tokens: 10}

    for {inclusive?, expected} <- [{false, :unknown}, {true, {:ok, 0.8}}] do
      complete = reported |> Map.put(:input_includes_cached, inclusive?) |> Usage.normalized()

      missing_creation =
        reported
        |> Map.delete(:cache_creation_tokens)
        |> Map.put(:input_includes_cached, inclusive?)
        |> Usage.normalized()

      aggregate = Usage.sum([complete, missing_creation])
      unavailable = put_in(complete.accounting["availability"]["cache_write"], "unavailable")

      assert aggregate.accounting["availability"]["cache_write"] == "partial"
      assert Usage.cache_hit_ratio(aggregate) == expected
      assert Usage.cache_hit_ratio(unavailable) == expected
    end
  end

  defp usage(semantics, input, read, creation) do
    %Usage{
      input_tokens: input,
      output_tokens: 0,
      details: %{"cache_read_input_tokens" => read, "cache_creation_input_tokens" => creation},
      accounting: %{
        "input_semantics" => semantics,
        "availability" => %{
          "input" => "available",
          "cache_read" => "available",
          "cache_write" => "available"
        }
      }
    }
  end
end
