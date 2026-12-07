Code.require_file("source.exs", __DIR__)

defmodule G3.EmbeddingBudget do
  @behaviour ExAgent.UsageLimits.Budget.Adapter

  @impl true
  def reserve(ledger, request, timeout) do
    Agent.get_and_update(
      ledger,
      fn state ->
        if state.remaining >= request.amount and length(state.holds) < state.admissions do
          hold = %{id: request.id, amount: request.amount, settlement: :pending}
          {:ok, %{state | holds: [hold | state.holds], remaining: state.remaining - hold.amount}}
        else
          {{:deny, :infinity}, state}
        end
      end,
      timeout
    )
  end

  @impl true
  def settle(ledger, id, settlement, timeout) do
    Agent.update(
      ledger,
      fn state ->
        holds =
          Enum.map(state.holds, fn
            %{id: ^id, settlement: :pending} = hold -> %{hold | settlement: settlement}
            hold -> hold
          end)

        %{state | holds: holds}
      end,
      timeout
    )
  end
end

defmodule G3.EmbeddingsQualification do
  alias ExAgent.{Embeddings, RateLimiter, UsageCoverage}
  alias ExAgent.Test.MCPHTTPServer
  alias ExAgent.UsageLimits.{Budget, Money}

  @openai "openai:text-embedding-3-small"
  @google "google:gemini-embedding-001"
  @cohere "cohere:rerank-v3.5"
  @cases ~w(openai_embed google_embed rerank)
  @reserve_cents 2
  @text "A green lantern stood in the window of the lighthouse while a sailor watched the waves. " <>
          "On the table nearby, a pencil, a map, and a compass marked the safest route to the harbor."
  @query "Which city is the capital of France?"
  @documents [
    "A lantern lights the deck.",
    "Paris is the capital of France.",
    "An oak has leaves."
  ]

  def main(argv) do
    {opts, []} =
      OptionParser.parse!(argv,
        strict: [
          live: :boolean,
          offline_check: :boolean,
          artifacts: :string,
          budget_usd: :float,
          cases: :string
        ]
      )

    path = opts[:artifacts]

    unless is_binary(path) and path != "" do
      IO.puts(:stderr, "Supply --artifacts DIRECTORY for the qualification results.")
      System.halt(64)
    end

    live = opts[:live] == true
    cases = String.split(opts[:cases] || Enum.join(@cases, ","), ",")
    budget_usd = opts[:budget_usd] || if(not live, do: 0.20)
    reserved_usd = @reserve_cents * length(cases) / 100

    unless live != (opts[:offline_check] == true) and cases == Enum.uniq(cases) and
             Enum.all?(cases, &(&1 in @cases)) and is_number(budget_usd) and
             budget_usd >= reserved_usd and budget_usd <= 0.20 do
      IO.puts(:stderr, "Select a mode and set --budget-usd between #{reserved_usd} and 0.20.")
      System.halt(64)
    end

    models = Enum.map(cases, &profile(&1, live))
    version = to_string(Application.spec(:req_llm, :vsn))
    true = version == "1.32.0"

    for {name, model, _key} <- models do
      validator = if name == "rerank", do: ReqLLM.Rerank, else: ReqLLM.Embedding
      {:ok, _} = validator.validate_model(model)
    end

    :ok = File.mkdir(path)
    :ok = File.chmod(path, 0o700)
    source = G3.Source.fingerprint()

    manifest = %{
      live: live,
      source: source,
      req_llm: version,
      budget_usd: budget_usd,
      reserved_usd: reserved_usd
    }

    write(path, "manifest.json", manifest)

    {:ok, ledger} =
      Agent.start_link(fn ->
        %{remaining: Money.to_microcents(budget_usd * 100), holds: [], admissions: length(cases)}
      end)

    budget = Budget.new(adapter: {G3.EmbeddingBudget, ledger}, reservation_cents: @reserve_cents)
    results = Enum.map(models, &run_case(&1, live, budget, ledger))
    true = G3.Source.fingerprint() == source

    known = for %{estimated_cost_usd: cost} <- results, is_number(cost), do: cost

    summary = %{
      live: live,
      cases: results,
      accepted: Enum.all?(results, & &1.accepted),
      reservation_usd: reserved_usd,
      estimated_subtotal_usd: if(known != [], do: Float.round(Enum.sum(known), 10)),
      unpriced_requests:
        Enum.sum(for %{requests: requests, estimated_cost_usd: nil} <- results, do: requests)
    }

    write(path, "summary.json", summary)
    IO.puts(Jason.encode!(summary))
    if not summary.accepted, do: System.halt(1)
  end

  defp profile("openai_embed" = name, _), do: {name, @openai, "OPENAI_API_KEY"}
  defp profile("google_embed" = name, _), do: {name, @google, "GOOGLE_API_KEY"}
  defp profile("rerank" = name, false), do: {name, @cohere, "COHERE_API_KEY"}

  defp profile("rerank" = name, true) do
    routes = [
      {@cohere, "COHERE_API_KEY"},
      {"superlinked:Qwen/Qwen3-Reranker-4B", "SIE_API_KEY"},
      {"superlinked:Qwen/Qwen3-Reranker-4B", "SUPERLINKED_API_KEY"},
      {"albert:bge-reranker-v2-m3", "ALBERT_API_KEY"}
    ]

    {model, key} = Enum.find(routes, fn {_, key} -> System.get_env(key) not in [nil, ""] end)
    {name, model, key}
  end

  defp run_case({name, model, key}, live, budget, ledger) do
    prior_holds = Agent.get(ledger, &length(&1.holds))
    req = if live, do: [api_key: System.fetch_env!(key)], else: fixture(name)
    {:ok, counter} = Agent.start_link(fn -> 0 end)
    handler = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(handler, [:finch, :request, :start], &__MODULE__.observe/4, counter)

    limiter = :g3_embeddings_limiter
    provider = String.split(model, ":", parts: 2) |> hd()

    {:ok, pid} =
      RateLimiter.start_link(
        name: limiter,
        limits: %{provider => [rpm: 1, tpm: 512, concurrency: 1]}
      )

    opts = [
      spend_budget: budget,
      rate_limiter: limiter,
      estimated_tokens: 512,
      max_input_bytes: 1024
    ]

    req = request_options(name, req)
    opts = Keyword.put(opts, :req_llm, req)

    result =
      try do
        if name == "rerank" do
          Embeddings.rerank(model, @query, @documents, opts)
        else
          Embeddings.embed(model, @text, opts)
        end
      after
        :telemetry.detach(handler)
        GenServer.stop(pid)
      end

    requests = Agent.get(counter, & &1)
    Agent.stop(counter)

    {holds, receipt} =
      Agent.get(ledger, fn %{holds: holds} -> {length(holds), List.first(holds)} end)

    settlement = settlement(receipt)
    {accepted, projection, estimated_usd} = project(result, name)

    %{
      name: name,
      model: model,
      accepted:
        accepted and requests == 1 and holds == prior_holds + 1 and
          matching_settlement?(settlement, result),
      requests: requests,
      settlement: settlement,
      estimated_cost_usd: estimated_usd,
      evidence: projection
    }
  end

  defp request_options("openai_embed", req), do: [dimensions: 16] ++ req
  defp request_options("google_embed", req), do: [dimensions: 128] ++ req
  defp request_options("rerank", req), do: [top_n: 2] ++ req

  defp project({:ok, result}, name) do
    usage = result.usage
    coverage = UsageCoverage.project(usage)
    estimate = if is_number(coverage.cost_cents), do: coverage.cost_cents / 100

    evidence = %{
      usage_status: coverage.usage_status,
      input_tokens: usage.input_tokens,
      output_tokens: usage.output_tokens,
      search_units: get_in(usage.units, ["rerank_search_units", "value"])
    }

    case result do
      %{vectors: [vector]} when is_list(vector) ->
        dimensions = length(vector)
        expected = if name == "openai_embed", do: 16, else: 128

        metered? =
          name != "openai_embed" or
            (is_integer(usage.input_tokens) and is_number(estimate) and estimate > 0)

        {dimensions == expected and metered?, Map.put(evidence, :dimensions, dimensions),
         estimate}

      %{results: [%{index: 1}, %{index: other}]} when other in [0, 2] ->
        {true, Map.put(evidence, :relevant_document_first, true), estimate}

      _ ->
        {false, evidence, estimate}
    end
  end

  defp project({:error, %Embeddings.Error{reason: reason, status: status}}, _) do
    {false, %{diagnostic: ExAgent.ErrorProjection.diagnostic(reason), status: status}, nil}
  end

  defp settlement(%{settlement: {:priced, microcents}}), do: %{priced_microcents: microcents}
  defp settlement(%{settlement: {:partial, microcents}}), do: %{subtotal_microcents: microcents}
  defp settlement(%{settlement: :pending}), do: :pending
  defp settlement(_), do: :missing

  defp matching_settlement?(:pending, {:ok, %{usage: usage}}),
    do: is_nil(ExAgent.Message.Usage.estimated_cost(usage))

  defp matching_settlement?(%{priced_microcents: charged}, {:ok, %{usage: usage}}),
    do: charged == Money.to_microcents(ExAgent.Message.Usage.estimated_cost(usage))

  defp matching_settlement?(%{subtotal_microcents: subtotal}, {:ok, %{usage: usage}}),
    do: subtotal == Money.to_microcents(UsageCoverage.subtotal(usage))

  defp matching_settlement?(_, _), do: false

  def observe(_, _, %{request: %{path: path}}, counter) do
    if String.ends_with?(path, ["/embeddings", ":embedContent", "/rerank"]) or
         String.starts_with?(path, "/v1/score/") do
      Agent.update(counter, &(&1 + 1))
    end
  end

  defp fixture(name) do
    {path, body} =
      case name do
        "openai_embed" ->
          {"/v1",
           %{
             data: [%{index: 0, embedding: List.duplicate(0.125, 16)}],
             usage: %{prompt_tokens: 44}
           }}

        "google_embed" ->
          {"/v1beta", %{embedding: %{values: List.duplicate(0.125, 128)}}}

        "rerank" ->
          {"",
           %{
             results: [%{index: 0, relevance_score: 0.1}, %{index: 1, relevance_score: 0.9}],
             meta: %{billed_units: %{search_units: 1}}
           }}
      end

    reply = {200, [{"content-type", "application/json"}], Jason.encode!(body)}
    {:ok, server} = MCPHTTPServer.start_link(owner: self(), handler: fn _ -> reply end)

    [
      api_key: "offline-only",
      base_url: String.replace_suffix(MCPHTTPServer.url(server), "/mcp", path)
    ]
  end

  defp write(path, name, value),
    do: File.write!(Path.join(path, name), Jason.encode!(value, pretty: true))
end

G3.EmbeddingsQualification.main(System.argv())
