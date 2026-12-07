for f <-
      ~w(source stress32_transport coord32_transport coordload32_transport coordload32_actor coordload32_traffic coordload32_recovery coordload32_soak) do
  Code.require_file(f <> ".exs", __DIR__)
end

defmodule G3.CoordLoad do
  alias G3.CoordLoad.{Traffic, Recovery, Soak, Transport}
  alias G3.Stress32.Transport, as: Ledger
  alias ExAgent.{Coordination.Actors, Coordination.Bus, Jobs, Store}

  @plan [
    fanout_64: {Traffic, 64},
    cancel_race_x50: {Traffic, 50},
    topology_crash_pg: {Recovery, 5},
    composition_long: {Recovery, 6},
    live_process_relay: {Traffic, 8},
    soak_10min: {Soak, 21}
  ]

  def main(argv) do
    {opts, []} =
      OptionParser.parse!(argv,
        strict: [
          live: :boolean,
          offline_check: :boolean,
          budget_usd: :string,
          cases: :string,
          artifacts: :string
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
    reserve = Enum.sum(for {_, {_, n}} <- plan, do: n * Ledger.allowance(8192, 96))
    {budget, ""} = Decimal.parse(Keyword.fetch!(opts, :budget_usd))

    true =
      Decimal.compare(budget, "15") != :gt and Decimal.compare(budget, Ledger.usd(reserve)) != :lt

    dir = Keyword.fetch!(opts, :artifacts)
    :ok = File.mkdir(dir)
    :ok = File.chmod(dir, 0o700)
    Logger.configure(level: :none)
    Process.register(self(), __MODULE__)
    source = G3.Source.fingerprint()

    Ledger.write(dir, "manifest.json", %{
      source: source,
      model: Ledger.spec(),
      live: live,
      req_llm: to_string(Application.spec(:req_llm, :vsn)),
      peak_limit: 16,
      max_wire_bytes: 8192,
      max_tokens: 96,
      budget_usd: Decimal.to_string(budget),
      reserve_usd: Ledger.usd(reserve),
      rates_nano_usd_per_token: Ledger.rates(),
      caps: Map.new(plan, fn {k, {_, n}} -> {k, n} end)
    })

    reports =
      for {name, {mod, n}} <- plan do
        ctx =
          Ledger.open(dir, name, {n, 8192, 96}, live)
          |> Map.merge(%{owner: self(), table: :ets.new(:observations, [:set, :public])})

        runtime = %Actors{
          registry: __MODULE__.Registry,
          supervisor: __MODULE__.Actors,
          jobs: __MODULE__.Jobs,
          max_directives_per_signal: 1,
          max_resources: 4,
          max_state_bytes: 65_536,
          checkpoint_store: Actors.CheckpointStore.store(:ets, namespace: to_string(name))
        }

        {:ok, sup} =
          Supervisor.start_link(
            [
              {Jobs, name: runtime.jobs, max_running: 64, max_finished: 128},
              {Actors, runtime},
              {Bus, name: __MODULE__.Bus},
              {Store.ETS, name: __MODULE__.Workflow},
              {Finch,
               name: __MODULE__.Finch,
               pools: %{default: [protocols: [:http1], size: 16, count: 1]}}
            ],
            strategy: :one_for_one
          )

        handler = make_ref()

        :ok =
          :telemetry.attach_many(
            handler,
            [[:finch, :send, :start], [:finch, :recv, :start], [:finch, :recv, :stop]],
            &Transport.event/4,
            nil
          )

        {checks, observed} =
          try do
            apply(mod, name, [Actors.partition(runtime, name), ctx])
          rescue
            e ->
              # Diagnostics never include request terms, headers, prompts or exception messages.
              stack =
                for {m, f, _, loc} <- Enum.take(__STACKTRACE__, 5),
                    do: "#{inspect(m)}.#{f}:#{loc[:line]}"

              {%{completed: false}, %{error: inspect(e.__struct__), stack: stack}}
          after
            :telemetry.detach(handler)
            Supervisor.stop(sup)
          end

        calls = Ledger.calls(ctx)

        checks =
          Map.put(
            checks,
            :admissions_bounded,
            length(calls) <= n and
              Enum.all?(
                calls,
                &(Transport.count(ctx.table, {:attempt, &1.tag}) == 1 and
                    (&1.nano_usd == nil or &1.nano_usd <= Ledger.allowance(8192, 96)))
              )
          )

        report = %{
          case: name,
          checks: checks,
          accepted: Enum.all?(checks, fn {_, v} -> v === true end),
          observed: observed,
          totals: totals(calls)
        }

        Ledger.write(dir, "#{name}.json", report)
        Agent.stop(ctx.ledger)
        :ets.delete(ctx.table)
        {name, report, calls}
      end

    calls = Enum.flat_map(reports, &elem(&1, 2))
    accepted = Enum.all?(reports, &elem(&1, 1).accepted) and source == G3.Source.fingerprint()

    summary = %{
      accepted: accepted,
      live: live,
      provider_admissions: if(live, do: length(calls), else: 0),
      totals: totals(calls),
      reserved_usd: Ledger.usd(reserve),
      invoice_usd: nil,
      cases: Map.new(reports, fn {name, r, _} -> {name, r.accepted} end)
    }

    Ledger.write(dir, "summary.json", summary)
    IO.puts(Jason.encode!(summary))
    unless accepted, do: System.halt(1)
  end

  defp totals(calls) do
    totals =
      Map.new([:input, :output, :read, :write, :nano_usd], fn k ->
        observed = for c <- calls, is_integer(c[k]), do: c[k]
        {k, if(observed != [], do: Enum.sum(observed))}
      end)

    Map.merge(totals, %{
      admissions: length(calls),
      unpriced: Enum.count(calls, &is_nil(&1.nano_usd)),
      known_usd: totals.nano_usd && Ledger.usd(totals.nano_usd)
    })
  end
end

G3.CoordLoad.main(System.argv())
