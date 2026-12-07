defmodule ExAgent.Coordination.RouterTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ExAgent.Coordination.{Router, Signal}

  # Independent regex oracle compiled directly from pattern syntax to cross-check
  # the two-pointer segment matcher without sharing its implementation.
  defp oracle_matches?(type, pattern) do
    if Signal.valid_type?(type) and Router.valid_pattern?(pattern) do
      regex = pattern_to_oracle_regex(pattern)
      Regex.match?(regex, type)
    else
      false
    end
  end

  defp pattern_to_oracle_regex(pattern) do
    segments = String.split(pattern, ".")
    body = build_oracle_regex(segments)
    Regex.compile!("\\A" <> body <> "\\z")
  end

  defp build_oracle_regex(["**"]), do: "[A-Za-z0-9_-]+(?:\\.[A-Za-z0-9_-]+)*"
  defp build_oracle_regex(["*" | []]), do: "[A-Za-z0-9_-]+"
  defp build_oracle_regex([lit | []]), do: Regex.escape(lit)

  defp build_oracle_regex(["**" | rest]) do
    "(?:[A-Za-z0-9_-]+\\.)*" <> build_oracle_regex(rest)
  end

  defp build_oracle_regex(["*", "**"]) do
    "[A-Za-z0-9_-]+(?:\\.[A-Za-z0-9_-]+)*"
  end

  defp build_oracle_regex([lit, "**"]) do
    Regex.escape(lit) <> "(?:\\.[A-Za-z0-9_-]+)*"
  end

  defp build_oracle_regex(["*" | rest]) do
    "[A-Za-z0-9_-]+\\." <> build_oracle_regex(rest)
  end

  defp build_oracle_regex([lit | rest]) do
    Regex.escape(lit) <> "\\." <> build_oracle_regex(rest)
  end

  # Generators for patterns and types covering edge cases (a.**.b, user.*.foo.**,
  # ** at start/middle/end, and literal prefixes).
  defp segment_gen do
    StreamData.member_of([
      "a",
      "b",
      "c",
      "user",
      "order",
      "foo",
      "bar",
      "eu",
      "paid",
      "123",
      "x_1"
    ])
  end

  defp type_gen do
    StreamData.one_of([
      StreamData.member_of([
        "a",
        "a.b",
        "a.c.b",
        "a.b.c.b",
        "user",
        "user.profile.updated",
        "user.123.foo",
        "user.123.foo.bar",
        "user.123.foo.bar.baz",
        "order.paid",
        "order.eu.paid"
      ]),
      StreamData.list_of(segment_gen(), min_length: 1, max_length: 6)
      |> StreamData.map(&Enum.join(&1, "."))
    ])
  end

  defp pattern_gen do
    token_gen =
      StreamData.frequency([
        {5, segment_gen()},
        {2, StreamData.constant("*")},
        {2, StreamData.constant("**")}
      ])

    generated_pattern =
      StreamData.list_of(token_gen, min_length: 1, max_length: 6)
      |> StreamData.map(&collapse_consecutive_multi/1)
      |> StreamData.map(&Enum.join(&1, "."))

    StreamData.one_of([
      StreamData.member_of([
        "a.**.b",
        "user.*.foo.**",
        "**",
        "**.b",
        "a.**",
        "**.foo.**",
        "user",
        "order",
        "order.*",
        "order.**.paid",
        "order.eu.paid",
        "*",
        "*.*"
      ]),
      generated_pattern
    ])
  end

  defp collapse_consecutive_multi(tokens) do
    Enum.reduce(tokens, [], fn
      "**", ["**" | _] = acc -> acc
      token, acc -> [token | acc]
    end)
    |> Enum.reverse()
  end

  describe "StreamData properties" do
    property "route/2 returns exactly the routes whose matches?/2 is true (and agrees with independent regex oracle)" do
      check all(
              patterns <- StreamData.list_of(pattern_gen(), min_length: 1, max_length: 16),
              type <- type_gen()
            ) do
        routes =
          patterns
          |> Enum.with_index()
          |> Enum.map(fn {pattern, idx} ->
            {pattern, {:target, idx}, id: {:route, idx}}
          end)

        router = Router.new!(routes)
        signal = Signal.new!(type)

        matched_by_signal = Router.route(router, signal)
        matched_by_type = Router.route(router, type)
        assert matched_by_signal == matched_by_type

        expected_ids =
          routes
          |> Enum.filter(fn {pattern, _target, _opts} ->
            m = Router.matches?(type, pattern)
            assert m == oracle_matches?(type, pattern)
            m
          end)
          |> Enum.map(fn {_pattern, _target, opts} -> opts[:id] end)
          |> MapSet.new()

        actual_ids = MapSet.new(matched_by_signal, & &1.id)
        assert actual_ids == expected_ids
      end
    end

    property "route/2 always obeys total order (priority desc, specificity desc, registration order asc)" do
      route_gen =
        StreamData.tuple({
          pattern_gen(),
          StreamData.integer(-100..100),
          StreamData.boolean()
        })

      check all(
              raw_routes <- StreamData.list_of(route_gen, min_length: 2, max_length: 15),
              type <- type_gen()
            ) do
        routes =
          raw_routes
          |> Enum.with_index()
          |> Enum.map(fn {{pattern, prio, guarded?}, idx} ->
            opts =
              [id: idx, priority: prio] ++
                if(guarded?, do: [where: fn _sig -> true end], else: [])

            {pattern, idx, opts}
          end)

        router = Router.new!(routes)
        signal = Signal.new!(type)
        matches = Router.route(router, signal)

        sort_keys =
          Enum.map(matches, fn %{id: idx, pattern: pattern, priority: prio} ->
            segs = String.split(pattern, ".")
            lit = Enum.count(segs, &(&1 not in ["*", "**"]))
            multi = Enum.count(segs, &(&1 == "**"))
            single = Enum.count(segs, &(&1 == "*"))
            {-prio, -lit, multi, -single, idx}
          end)

        assert sort_keys == Enum.sort(sort_keys)
      end
    end
  end

  describe "matching invariants (P1a, P1b, P1c and wildcard positions)" do
    test "literal prefix does not match deeper types (P1a)" do
      router = Router.new!([{"user", :exact_user}])
      sig = Signal.new!("user.profile.updated")

      assert Router.matches?("user.profile.updated", "user") == false
      assert Router.route(router, sig) == []
      assert [%{target: :exact_user}] = Router.route(router, Signal.new!("user"))
    end

    test "a.**.b matches a.b (zero segments) as well as deeper paths (P1b)" do
      router = Router.new!([{"a.**.b", :multi}])

      for type <- ["a.b", "a.x.b", "a.x.y.z.b", "a.b.c.b"] do
        assert Router.matches?(type, "a.**.b") == true
        assert [%{target: :multi}] = Router.route(router, Signal.new!(type))
      end

      for type <- ["a", "b", "a.c", "x.a.b", "a.b.c"] do
        assert Router.matches?(type, "a.**.b") == false
        assert Router.route(router, Signal.new!(type)) == []
      end
    end

    test "user.*.foo.** matches identically in matches?/2 and route/2 (P1c)" do
      router = Router.new!([{"user.*.foo.**", :mix}])

      for type <- ["user.123.foo", "user.123.foo.bar", "user.abc.foo.bar.baz"] do
        assert Router.matches?(type, "user.*.foo.**") == true
        assert [%{target: :mix}] = Router.route(router, Signal.new!(type))
      end

      for type <- ["user.foo.bar", "user.1.2.foo.bar", "other.123.foo.bar"] do
        assert Router.matches?(type, "user.*.foo.**") == false
        assert Router.route(router, Signal.new!(type)) == []
      end
    end

    test "** works at beginning, middle, end, standalone, and multiple non-consecutive positions" do
      assert Router.matches?("a", "**") == true
      assert Router.matches?("a.b.c", "**") == true
      assert Router.matches?("b", "**.b") == true
      assert Router.matches?("a.x.b", "**.b") == true
      assert Router.matches?("a.b.c", "**.b") == false
      assert Router.matches?("a", "a.**") == true
      assert Router.matches?("a.b.c", "a.**") == true
      assert Router.matches?("x.a", "a.**") == false
      assert Router.matches?("a.b", "**.a.**.b.**") == true
      assert Router.matches?("x.a.y.b.z", "**.a.**.b.**") == true
      assert Router.matches?("x.b.y.a.z", "**.a.**.b.**") == false
    end

    test "multiple ** wildcards avoid exponential backtracking on adversarial inputs" do
      pattern = "**.a.**.a.**.a.**.a.**.a.**.b"
      type = Enum.join(List.duplicate("a", 40) ++ ["c"], ".")

      {elapsed_us, matched?} = :timer.tc(fn -> Router.matches?(type, pattern) end)
      assert matched? == false
      assert elapsed_us < 50_000
    end

    test "matches?/2 returns false on invalid types or patterns" do
      assert Router.matches?("", "a") == false
      assert Router.matches?("a..b", "**") == false
      assert Router.matches?("a.*", "**") == false
      assert Router.matches?("a.b", "") == false
      assert Router.matches?("a.b", "a..b") == false
      assert Router.matches?("a.b", "**.**") == false
      assert Router.matches?(:atom, "**") == false
      assert Router.matches?("a.b", :atom) == false
    end
  end

  describe "total ordering (P1d, P1f, priority dominance, SP1)" do
    test "preserves registration order (FIFO) at equal priority and specificity (P1d)" do
      router =
        Router.new!([
          {"evt.x", :first},
          {"evt.x", :second},
          {"evt.x", :third}
        ])

      targets = router |> Router.route(Signal.new!("evt.x")) |> Enum.map(& &1.target)
      assert targets == [:first, :second, :third]

      {:ok, router} = Router.add(router, {"evt.x", :fourth})
      targets = router |> Router.route(Signal.new!("evt.x")) |> Enum.map(& &1.target)
      assert targets == [:first, :second, :third, :fourth]
    end

    test "specific route with where: beats ** at equal priority (P1f)" do
      router =
        Router.new!([
          {"**", :catchall},
          {"order.paid", :specific_guarded, where: fn s -> s.data.total > 10 end}
        ])

      sig = Signal.new!("order.paid", %{total: 50})
      targets = router |> Router.route(sig) |> Enum.map(& &1.target)
      assert targets == [:specific_guarded, :catchall]
    end

    test "explicit priority dominates pattern specificity" do
      router =
        Router.new!([
          {"order.eu.paid", :exact_default, priority: 0},
          {"**", :catchall_high, priority: 10},
          {"order.eu.paid", :exact_low, priority: -5},
          {"order.*", :single_high, priority: 10},
          {"order.eu.paid", :exact_max, priority: 100}
        ])

      sig = Signal.new!("order.eu.paid")
      targets = router |> Router.route(sig) |> Enum.map(& &1.target)
      assert targets == [:exact_max, :catchall_high, :exact_default, :exact_low]
    end

    test "SP1 scenario: wildcard routing and deterministic precedence" do
      router =
        Router.new!([
          {"order", :exact_order},
          {"order.*", :single_order},
          {"order.**.paid", :multi_order_paid},
          {"order.eu.paid", :exact_eu_paid},
          {"order.eu.paid", :guarded_eu_paid, where: fn s -> s.data.total > 100 end},
          {"evt.x", :h1},
          {"evt.x", :h2},
          {"evt.x", :h3}
        ])

      eu_paid = Signal.new!("order.eu.paid", %{total: 200})

      assert Enum.map(Router.route(router, eu_paid), & &1.target) == [
               :exact_eu_paid,
               :guarded_eu_paid,
               :multi_order_paid
             ]

      eu_small = Signal.new!("order.eu.paid", %{total: 50})

      assert Enum.map(Router.route(router, eu_small), & &1.target) == [
               :exact_eu_paid,
               :multi_order_paid
             ]

      order_paid = Signal.new!("order.paid", %{total: 200})

      assert Enum.map(Router.route(router, order_paid), & &1.target) == [
               :multi_order_paid,
               :single_order
             ]

      evt = Signal.new!("evt.x")
      assert Enum.map(Router.route(router, evt), & &1.target) == [:h1, :h2, :h3]
    end
  end

  describe "mutation, validation, max_routes, and guard semantics (P1e)" do
    test "remove/2 deletes only the route matching id and keeps sibling routes on the same pattern" do
      router =
        Router.new!([
          {"order.*", :first, id: :r1},
          {"order.*", :second, id: :r2},
          {"order.*", :third, id: "order.*"}
        ])

      assert Router.size(router) == 3

      {:ok, router} = Router.remove(router, :r1)
      assert Router.size(router) == 2

      targets = router |> Router.route(Signal.new!("order.paid")) |> Enum.map(& &1.target)
      assert targets == [:second, :third]

      # Removing by an unknown id is a no-op.
      {:ok, unchanged} = Router.remove(router, :nonexistent)
      assert unchanged == router

      # Removing by an id whose value happens to be the pattern string removes only that route.
      {:ok, router} = Router.remove(router, "order.*")
      assert Enum.map(Router.route(router, Signal.new!("order.paid")), & &1.target) == [:second]
    end

    test "sequence order stays strictly monotonic across remove/2 and add/2" do
      router =
        Router.new!([
          {"evt.a", :first, id: :r1},
          {"evt.a", :second, id: :r2}
        ])

      {:ok, router} = Router.remove(router, :r1)
      {:ok, router} = Router.add(router, {"evt.a", :third, id: :r3})

      assert Enum.map(Router.route(router, "evt.a"), & &1.target) == [:second, :third]
    end

    test "invalid patterns fail before compiling any route in new/2, new!/2, and add/2" do
      invalid_patterns = [
        {"", :empty},
        {"a..b", :consecutive_dots},
        {"**.**", :consecutive_multi_wildcard},
        {"a.**.**.b", :consecutive_multi_wildcard},
        {".a", :invalid_segment},
        {"a.", :invalid_segment},
        {".", :invalid_segment},
        {"a.***", :invalid_segment},
        {"a.b*", :invalid_segment},
        {"a.*b", :invalid_segment},
        {"a.café", :invalid_segment},
        {"a.b\n", :invalid_segment},
        {"a. b", :invalid_segment},
        {:atom_pat, :not_a_string},
        {123, :not_a_string}
      ]

      for {bad_pattern, expected_detail} <- invalid_patterns do
        assert Router.valid_pattern?(bad_pattern) == false

        # Valid route precedes invalid route: batch must fail atomically.
        assert {:error, {:invalid_pattern, ^expected_detail}} =
                 Router.new([{"valid.route", :ok_target}, {bad_pattern, :bad_target}])

        assert_raise ArgumentError, ~r/invalid Coordination\.Router pattern/, fn ->
          Router.new!([{"valid.route", :ok_target}, {bad_pattern, :bad_target}])
        end
      end

      router = Router.new!([{"existing.route", :existing}])

      assert {:error, {:invalid_pattern, :consecutive_dots}} =
               Router.add(router, [{"valid.new", :ok}, {"bad..pat", :bad}])

      assert Router.size(router) == 1
    end

    test "enforces max_routes in new/2 and add/2 and recovers capacity after remove/2" do
      assert {:error, {:max_routes_exceeded, 2}} =
               Router.new([{"a", :t1}, {"b", :t2}, {"c", :t3}], max_routes: 2)

      assert_raise ArgumentError, ~r/max_routes/, fn ->
        Router.new!([{"a", :t1}, {"b", :t2}], max_routes: 1)
      end

      {:ok, router} = Router.new([{"a", :t1, id: :r1}, {"b", :t2, id: :r2}], max_routes: 2)
      assert {:error, {:max_routes_exceeded, 2}} = Router.add(router, {"c", :t3})
      assert Router.size(router) == 2

      {:ok, router} = Router.remove(router, :r1)
      assert {:ok, router} = Router.add(router, {"c", :t3, id: :r3})
      assert Router.size(router) == 2
    end

    test "rejects duplicate explicit route IDs" do
      assert {:error, {:duplicate_route_id, :dup}} =
               Router.new([{"a", :t1, id: :dup}, {"b", :t2, id: :dup}])

      router = Router.new!([{"a", :t1, id: :dup}])

      assert {:error, {:duplicate_route_id, :dup}} =
               Router.add(router, {"b", :t2, id: :dup})
    end

    test "where: predicate accessing s.data.total registers without ever being called on a fake signal (P1e)" do
      test_pid = self()

      router =
        Router.new!([
          {"order.paid", :big_order,
           where: fn s ->
             send(test_pid, {:where_called, s.id})
             s.data.total > 100
           end}
        ])

      refute_received {:where_called, _}

      big = Signal.new!("order.paid", %{total: 250})
      assert [%{target: :big_order}] = Router.route(router, big)
      big_id = big.id
      assert_received {:where_called, ^big_id}

      small = Signal.new!("order.paid", %{total: 50})
      assert Router.route(router, small) == []

      # Bare type string skips guarded routes without constructing a synthetic signal.
      assert Router.route(router, "order.paid") == []
    end

    test "a where: predicate that raises, throws, or exits does not crash caller, counts as non-match, and emits candidate telemetry" do
      handler_id = "router-predicate-error-#{System.unique_integer([:positive])}"
      test_pid = self()

      :telemetry.attach(
        handler_id,
        [:exagent, :coordination, :router, :predicate_error],
        &__MODULE__.forward_telemetry/4,
        test_pid
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      router =
        Router.new!([
          {"order.paid", :raises, id: :r_raise, where: fn s -> raise "boom #{s.data.secret}" end},
          {"order.paid", :throws, id: :r_throw, where: fn _ -> throw(:halt) end},
          {"order.paid", :exits, id: :r_exit, where: fn _ -> exit(:killed_guard) end},
          {"order.paid", :survives, id: :r_ok}
        ])

      sig = Signal.new!("order.paid", %{secret: "TOP_SECRET_VALUE"})
      assert [%{id: :r_ok, target: :survives}] = Router.route(router, sig)

      assert_received {:telemetry_event, [:exagent, :coordination, :router, :predicate_error],
                       %{count: 1},
                       %{
                         route_id: :r_raise,
                         pattern: "order.paid",
                         signal_type: "order.paid",
                         kind: :error,
                         error_type: RuntimeError
                       } = meta1}

      refute inspect(meta1) =~ "TOP_SECRET_VALUE"

      assert_received {:telemetry_event, [:exagent, :coordination, :router, :predicate_error],
                       %{count: 1},
                       %{
                         route_id: :r_throw,
                         pattern: "order.paid",
                         signal_type: "order.paid",
                         kind: :throw,
                         error_type: :throw
                       }}

      assert_received {:telemetry_event, [:exagent, :coordination, :router, :predicate_error],
                       %{count: 1},
                       %{
                         route_id: :r_exit,
                         pattern: "order.paid",
                         signal_type: "order.paid",
                         kind: :exit,
                         error_type: :exit
                       }}
    end

    test "validates router and route options at the boundary with ArgumentError" do
      assert_raise ArgumentError, ~r/unknown or duplicate/, fn ->
        Router.new([], unknown: true)
      end

      assert_raise ArgumentError, ~r/:max_routes/, fn ->
        Router.new([], max_routes: 0)
      end

      assert_raise ArgumentError, ~r/:max_routes/, fn ->
        Router.new([], max_routes: :infinity)
      end

      assert_raise ArgumentError, ~r/proper list/, fn ->
        Router.new(Function.identity({"a.b", :t}))
      end

      assert_raise ArgumentError, ~r/unknown or duplicate/, fn ->
        Router.new([{"a.b", :t, bogus: 1}])
      end

      assert_raise ArgumentError, ~r/:priority/, fn ->
        Router.new([{"a.b", :t, priority: 101}])
      end

      assert_raise ArgumentError, ~r/:priority/, fn ->
        Router.new([{"a.b", :t, priority: -101}])
      end

      assert_raise ArgumentError, ~r/:priority/, fn ->
        Router.new([{"a.b", :t, priority: 1.5}])
      end

      assert_raise ArgumentError, ~r/:where/, fn ->
        Router.new([{"a.b", :t, where: :not_a_fn}])
      end

      assert_raise ArgumentError, ~r/:where/, fn ->
        Router.new([{"a.b", :t, where: fn _, _ -> true end}])
      end

      assert_raise ArgumentError, ~r/:id/, fn ->
        Router.new([{"a.b", :t, id: nil}])
      end

      router = Router.new!([])

      assert Router.routes(router) == []
      assert Router.route(router, "invalid..type") == []

      bad_signal = %Signal{id: "sig_1", type: "invalid..type", time: DateTime.utc_now()}
      assert Router.route(router, bad_signal) == []

      router = Router.add!(router, {"a.b", :target_ab, id: :ab, priority: 5})
      assert [%{id: :ab, pattern: "a.b", target: :target_ab, priority: 5}] = Router.routes(router)

      assert_raise ArgumentError, ~r/route input/, fn ->
        Router.route(router, :atom_type)
      end
    end
  end

  def forward_telemetry(event, measurements, metadata, pid) do
    send(pid, {:telemetry_event, event, measurements, metadata})
  end
end

defmodule ExAgent.Coordination.RouterAtomSafetyTest do
  use ExUnit.Case, async: false

  alias ExAgent.Coordination.{Router, Signal}

  test "routing 10,000 distinct signal types does not grow the atom table" do
    router =
      Router.new!([
        {"tenant_1.**", :t1},
        {"*.domain_500.*", :d500},
        {"**", :all}
      ])

    _ = Router.route(router, Signal.new!("warmup.type.0"))
    before_count = :erlang.system_info(:atom_count)

    for i <- 1..10_000 do
      type = "tenant_#{rem(i, 97)}.domain_#{i}.event_#{i}"
      matches = Router.route(router, type)
      assert matches != []
    end

    after_count = :erlang.system_info(:atom_count)
    assert after_count == before_count
  end
end
