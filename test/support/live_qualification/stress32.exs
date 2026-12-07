Code.require_file("source.exs", __DIR__)
Code.require_file("stress32_transport.exs", __DIR__)
Code.require_file("stress32_cases.exs", __DIR__)
Code.require_file("stress32_fixture.exs", __DIR__)
Code.require_file("stress32_stream.exs", __DIR__)

defmodule G3.Stress32 do
  alias G3.Stress32.{Cases, StreamCase, Transport}

  @plan [
    long_agent: {37, 95_000, 1536},
    history_roundtrip: {11, 95_000, 1536},
    prompt_cache: {5, 95_000, 512},
    large_context: {1, 2_500_000, 512},
    structured_bulk: {101, 8192, 512},
    parallel_tool_calls: {2, 8192, 512},
    reasoning_multiturn: {11, 95_000, 1536},
    stream_interrupt: {21, 8192, 1024},
    error_surface: {4, 8192, 128_001}
  ]

  def main(argv) do
    {opts, []} =
      OptionParser.parse!(argv,
        strict: [
          artifacts: :string,
          live: :boolean,
          offline_check: :boolean,
          budget_usd: :string,
          cases: :string
        ]
      )

    live = opts[:live] == true
    true = live != (opts[:offline_check] == true)

    names =
      if opts[:cases],
        do: String.split(opts[:cases], ","),
        else: Enum.map(Keyword.keys(@plan), &to_string/1)

    plan = Enum.filter(@plan, fn {name, _} -> to_string(name) in names end)
    true = plan != [] and length(plan) == length(names)
    true = "history_roundtrip" not in names or "long_agent" in names
    true = "reasoning_multiturn" not in names or "history_roundtrip" in names

    manifest =
      Map.new(plan, fn {name, {n, bytes, tokens}} ->
        {name,
         %{
           admissions: n,
           max_wire_bytes: bytes,
           max_output_tokens: tokens,
           reserve_nano_usd: n * Transport.allowance(bytes, tokens),
           estimated_ceiling_usd: Transport.usd(n * Transport.allowance(bytes, tokens))
         }}
      end)

    reserve = Enum.sum(for {_, v} <- manifest, do: v.reserve_nano_usd)
    {budget, ""} = Decimal.parse(Keyword.fetch!(opts, :budget_usd))

    true =
      Decimal.compare(budget, "2.50") != :gt and
        Decimal.compare(budget, Transport.usd(reserve)) != :lt

    dir = Keyword.fetch!(opts, :artifacts)
    :ok = File.mkdir(dir)
    :ok = File.chmod(dir, 0o700)
    Logger.configure(level: :none)
    source = G3.Source.fingerprint()

    Transport.write(dir, "manifest.json", %{
      model: Transport.spec(),
      source: source,
      live: live,
      req_llm: to_string(Application.spec(:req_llm, :vsn)),
      retries: 0,
      provider_concurrency: 1,
      rates_nano_usd_per_token: Transport.rates(),
      long_context: %{above_prompt_tokens: 100_000, multiplier: 5},
      budget_usd: Decimal.to_string(budget),
      reserved_usd: Transport.usd(reserve),
      cases: manifest
    })

    reports =
      for {name, limits} <- plan do
        ctx = Transport.open(dir, name, limits, live)
        started = System.monotonic_time(:millisecond)

        {checks, observed} =
          try do
            cond do
              reason = Transport.blocked() -> {%{provider_available: false}, %{skipped: reason}}
              name == :stream_interrupt -> StreamCase.run(ctx)
              true -> apply(Cases, name, [ctx])
            end
          rescue
            e ->
              [{m, f, _, loc} | _] = __STACKTRACE__

              {%{completed: false},
               %{error: inspect(e.__struct__), at: "#{inspect(m)}.#{f}:#{loc[:line]}"}}
          end

        calls = Transport.calls(ctx)
        Agent.stop(ctx.ledger)

        checks =
          Map.put(
            checks,
            :within_reservation,
            Enum.all?(calls, fn c ->
              c.nano_usd == nil or
                c.nano_usd <= Transport.allowance(elem(limits, 1), elem(limits, 2))
            end)
          )

        report = %{
          case: name,
          checks: checks,
          accepted: Enum.all?(checks, fn {_, v} -> v === true end),
          elapsed_ms: System.monotonic_time(:millisecond) - started,
          observed: observed,
          calls: length(calls),
          totals: totals(calls)
        }

        Transport.write(dir, "#{name}.json", report)
        {name, report}
      end

    calls =
      Enum.flat_map(plan, fn {n, _} ->
        File.read!(Path.join(dir, "#{n}-ledger.json")) |> Jason.decode!(keys: :atoms!)
      end)

    artifacts_clean =
      Path.wildcard(Path.join(dir, "*.json"))
      |> Enum.all?(fn p -> Cases.safe_diagnostic?(File.read!(p)) end)

    # Source fingerprints contain filenames, including the secrets-redaction
    # tests. Only response allowlists and fixed synthetic IDs reach receipts.
    accepted =
      artifacts_clean and source == G3.Source.fingerprint() and
        Enum.all?(reports, fn {_, r} -> r.accepted end)

    summary = %{
      accepted: accepted,
      artifacts_clean: artifacts_clean,
      live: live,
      provider_admissions: if(live, do: length(calls), else: 0),
      totals: totals(calls),
      invoice_usd: nil,
      reserved_usd: Transport.usd(reserve),
      cases: Map.new(reports, fn {n, r} -> {n, r.accepted} end)
    }

    Transport.write(dir, "summary.json", summary)
    IO.puts(Jason.encode!(summary))
    unless accepted, do: System.halt(1)
  end

  defp totals(calls) do
    measured = Enum.filter(calls, &is_integer(&1.nano_usd))

    sums =
      Map.new([:input, :output, :read, :write], fn k ->
        known = for c <- calls, is_integer(c[k]), do: c[k]
        {k, if(known != [], do: Enum.sum(known))}
      end)

    Map.merge(sums, %{
      priced: length(measured),
      unpriced: length(calls) - length(measured),
      known_usd:
        if(measured != [], do: Transport.usd(Enum.sum(Enum.map(measured, & &1.nano_usd))))
    })
  end
end

G3.Stress32.main(System.argv())
