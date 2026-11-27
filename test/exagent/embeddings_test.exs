defmodule ExAgent.EmbeddingsTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Continuation, Embeddings, RateLimiter, Run, RunError, Store, Tool, UsageLimits}
  alias ExAgent.Embeddings.Error
  alias ExAgent.Message.{Part.ToolCall, Part.ToolReturn, Usage}
  alias ExAgent.Models.Test
  alias ExAgent.Test.MCPHTTPServer
  alias ExAgent.Tool.ResultStore
  alias ExAgent.UsageLimits.Budget

  @openai "openai:text-embedding-3-small"
  @google "google:gemini-embedding-001"
  @cohere "cohere:rerank-v3.5"

  defmodule SpendProbe do
    @behaviour Budget.Adapter

    @impl true
    def reserve({owner, reply}, request, _) do
      send(owner, {:embedding_hold, request})
      reply
    end

    @impl true
    def settle({owner, _}, id, outcome, _) do
      send(owner, {:embedding_settlement, id, outcome})
      :ok
    end
  end

  test "the offline qualification CLI names the required artifacts directory" do
    beam = Path.join(Mix.Project.build_path(), "lib/*/ebin")
    script = Path.expand("../support/live_qualification/embeddings.exs", __DIR__)

    assert {output, 64} =
             System.cmd("elixir", ["-pa", beam, script, "--offline-check"],
               stderr_to_stdout: true,
               env: [{"ERL_FLAGS", "+S 2:2"}]
             )

    assert output =~ "Supply --artifacts DIRECTORY"
  end

  test "a stock embedding batch keeps input order and qualified input tokens" do
    {server, opts} =
      serve("/v1", %{
        "data" => [
          %{"index" => 1, "embedding" => [0.2, 0.3]},
          %{"index" => 0, "embedding" => [0.1, 0.4]}
        ],
        "usage" => %{"prompt_tokens" => 7, "total_tokens" => 7}
      })

    assert {:ok, %{vectors: [[0.1, 0.4], [0.2, 0.3]], usage: usage}} =
             Embeddings.embed(@openai, ["first", "second"], opts)

    assert usage.input_tokens == 7
    assert usage.output_tokens == nil
    assert usage.accounting["quality"] == "normalized"
    # Stock rounds the estimate for this short paid request to zero.
    assert Usage.estimated_cost(usage) == nil

    assert [%{path: "/v1/embeddings", json: %{"input" => ["first", "second"]}}] =
             MCPHTTPServer.journal(server)
  end

  test "explicit zero input tokens survive and blank stock usage stays unknown" do
    {server, opts} = serve("/v1", embedding(%{"prompt_tokens" => 0}))

    assert {:ok, %{usage: %{input_tokens: 0, output_tokens: nil}}} =
             Embeddings.embed(@openai, "input", opts)

    :ok = MCPHTTPServer.handler(server, fn _ -> json(200, embedding(%{})) end)

    assert {:ok, %{usage: %{input_tokens: nil, output_tokens: nil} = usage}} =
             Embeddings.embed(@openai, "input", opts)

    assert usage.accounting["quality"] == "unknown"
    assert Usage.estimated_cost(usage) == nil
  end

  test "a host input-token tariff settles an embedding without catalogue pricing" do
    {server, opts} =
      serve("/v1beta", %{
        "embedding" => %{"values" => [0.25]},
        "usageMetadata" => %{"promptTokenCount" => 7, "totalTokenCount" => 7}
      })

    opts = [spend_budget: spend(:ok), price_per_token_cents: 0.001] ++ opts

    assert {:ok, %{usage: %{input_tokens: 7, output_tokens: nil} = usage}} =
             Embeddings.embed(@google, "one", opts)

    assert Usage.estimated_cost(usage) == 0.007
    assert usage.accounting["cost"]["source"] == "estimator"
    assert_received {:embedding_hold, %{id: priced}}
    assert_received {:embedding_settlement, ^priced, {:priced, 7_000}}

    :ok =
      MCPHTTPServer.handler(server, fn _ ->
        json(200, %{"embedding" => %{"values" => [0.25]}})
      end)

    assert {:ok, %{usage: %{input_tokens: nil} = unknown}} =
             Embeddings.embed(@google, "one", [estimated_tokens: 7] ++ opts)

    assert Usage.estimated_cost(unknown) == nil
    assert_received {:embedding_hold, %{id: held}}
    refute_received {:embedding_settlement, ^held, _}
  end

  test "an embedding tariff is validated before IO and a zero tariff needs token evidence" do
    {server, opts} = serve("/v1", embedding(%{"prompt_tokens" => 0}))

    for invalid <- [-1, "0.0001", 100_000_000_000_000] do
      assert_raise ArgumentError, ~r/price_per_token_cents/, fn ->
        Embeddings.embed(@openai, "one", [price_per_token_cents: invalid] ++ opts)
      end
    end

    assert MCPHTTPServer.journal(server) == []

    assert {:ok, %{usage: usage}} =
             Embeddings.embed(@openai, "one", [price_per_token_cents: 0] ++ opts)

    assert usage.input_tokens == 0
    assert Usage.estimated_cost(usage) == 0

    :ok = MCPHTTPServer.handler(server, fn _ -> json(200, embedding(%{})) end)

    assert {:ok, %{usage: usage}} =
             Embeddings.embed(@openai, "one", [price_per_token_cents: 0] ++ opts)

    assert usage.input_tokens == nil
    assert Usage.estimated_cost(usage) == nil
  end

  test "the decoded embedding carries no borrowed payload and keeps stock Base64 format" do
    vector = Base.encode64(<<0.125::float-little-32>>)

    body = %{
      "data" => [%{"index" => 0, "embedding" => vector}],
      "ignored" => String.duplicate("x", 4096)
    }

    {_server, opts} = serve("/v1", body)
    opts = update_in(opts[:req_llm], &Keyword.put(&1, :encoding_format, "base64"))

    assert {:ok, %{vectors: [stored]}} = Embeddings.embed(@openai, "input", opts)
    assert stored == vector
    assert :binary.referenced_byte_size(stored) == byte_size(vector)
  end

  test "limits and invalid provider inputs reject before reserving or sending HTTP" do
    {server, opts} = serve("/v1", embedding(%{"prompt_tokens" => 200}))
    opts = [spend_budget: spend(:ok), max_input_bytes: 5, max_items: 2] ++ opts

    assert {:error, %Error{reason: :invalid_input}} = Embeddings.embed(@openai, ["ok", 1], opts)
    assert {:error, %Error{reason: :invalid_input}} = Embeddings.embed(@openai, <<255>>, opts)
    assert {:error, %Error{reason: :input_limit}} = Embeddings.embed(@openai, ["é", "éé"], opts)

    assert {:error, %Error{reason: :input_limit}} =
             Embeddings.embed(@openai, ["a", "b", "c"], opts)

    assert {:error, %Error{reason: :input_limit}} = Embeddings.rerank(@cohere, "é", ["🌍"], opts)
    assert {:error, %Error{reason: :unsupported_model}} = Embeddings.embed(@cohere, "one", opts)

    assert_raise ArgumentError, ~r/:batch_size/, fn ->
      Embeddings.rerank(@cohere, "a", ["b", "c"], req_llm: [batch_size: 1])
    end

    assert_raise ArgumentError, ~r/:max_retries/, fn ->
      Embeddings.embed(@openai, "one", req_llm: [max_retries: 1])
    end

    refute_received {:embedding_hold, _}
    assert MCPHTTPServer.journal(server) == []
  end

  test "TPM requires an explicit quote, and a declined spend hold releases the unused quota" do
    {server, opts} = serve("/v1", embedding(%{"prompt_tokens" => 200}))
    opts = [rate_limiter: quota(%{"openai" => [rpm: 1, tpm: 5]})] ++ opts

    assert {:error, %Error{reason: :token_estimate_required}} =
             Embeddings.embed(@openai, "one", opts)

    opts = [estimated_tokens: 5] ++ opts
    denial = {:usage_limit_exceeded, :budget_cents, {:retry_after_ms, :unknown}}

    assert {:error, %Error{reason: ^denial}} =
             Embeddings.embed(@openai, "one", [spend_budget: spend({:deny, :unknown})] ++ opts)

    assert_received {:embedding_hold, %{amount: 500_000}}
    assert MCPHTTPServer.journal(server) == []

    assert {:ok, %{usage: %{input_tokens: 200}}} = Embeddings.embed(@openai, "one", opts)

    assert {:error, %Error{reason: {:rate_limited, "openai", 60_000}}} =
             Embeddings.embed(@openai, "one", opts)

    assert [_one] = MCPHTTPServer.journal(server)
  end

  test "the budget settles a qualified estimate even when the vector exceeds retention" do
    {server, opts} = serve("/v1", embedding(%{"prompt_tokens" => 200}))

    assert {:error, %Error{reason: :output_limit, usage: usage}} =
             Embeddings.embed(
               @openai,
               "one",
               [spend_budget: spend(:ok), max_output_bytes: 1] ++ opts
             )

    assert usage.input_tokens == 200
    assert_in_delta Usage.estimated_cost(usage), 0.0004, 0.00000001
    assert_received {:embedding_hold, %{id: id, amount: 500_000}}
    assert_received {:embedding_settlement, ^id, {:priced, 400}}
    assert [_one] = MCPHTTPServer.journal(server)
  end

  test "a rerank unit price requires an observed quantity even at an explicit zero rate" do
    {server, opts} = serve("", ranks())
    opts = [spend_budget: spend(:ok), price_per_search_unit_cents: 0] ++ opts

    assert {:ok, %{usage: usage}} = Embeddings.rerank(@cohere, "query", ["first", "second"], opts)
    assert Usage.estimated_cost(usage) == nil
    assert usage.units["rerank_search_units"] == Usage.unavailable_unit()
    assert_received {:embedding_hold, %{id: unknown}}
    refute_received {:embedding_settlement, ^unknown, _}

    :ok = MCPHTTPServer.handler(server, fn _ -> json(200, ranks(0)) end)
    assert {:ok, %{usage: usage}} = Embeddings.rerank(@cohere, "query", ["first", "second"], opts)
    assert Usage.estimated_cost(usage) == 0
    assert usage.units["rerank_search_units"]["value"] == 0
    assert_received {:embedding_hold, %{id: known}}
    assert_received {:embedding_settlement, ^known, {:priced, 0}}
  end

  test "rerank rejects a negative provider index, conserving qualified usage" do
    body = %{ranks(1) | "results" => [%{"index" => -1, "relevance_score" => 0.8}]}
    {_server, opts} = serve("", body)

    assert {:error, %Error{reason: :invalid_response, usage: usage}} =
             Embeddings.rerank(@cohere, "query", ["first", "second"], opts)

    assert usage.units["rerank_search_units"]["value"] == 1
  end

  test "HTTP 503 is ambiguous, and the request is never automatically retried or redirected" do
    {server, opts} = serve("/v1", %{})
    :ok = MCPHTTPServer.handler(server, fn _ -> json(503, %{"error" => "private"}) end)

    opts =
      update_in(
        opts[:req_llm],
        &Keyword.put(&1, :req_http_options, max_retries: 3, redirect: true)
      )

    assert {:error, %Error{reason: :result_unconfirmed, status: 503} = failure} =
             Embeddings.embed(@openai, "one", opts)

    refute inspect(failure) =~ "private"
    :ok = MCPHTTPServer.handler(server, fn _ -> {307, [{"location", "/unexpected"}], ""} end)

    assert {:error, %Error{reason: :result_unconfirmed, status: 307}} =
             Embeddings.embed(@openai, "one", opts)

    assert Enum.map(MCPHTTPServer.journal(server), & &1.path) == [
             "/v1/embeddings",
             "/v1/embeddings"
           ]
  end

  test "unconfirmed embed and rerank tools leave unknown coverage in a metered run" do
    store = {ResultStore.ETS, start_supervised!({ResultStore.ETS, []})}
    embed_call = call("embed_texts", %{"texts" => ["one"]})

    for {operation, provider, path, request, name} <- [
          {:embed, @openai, "/v1", embed_call, "embed_texts"},
          {:rerank, @cohere, "", rerank_call(), "rerank_documents"}
        ] do
      {server, opts} = serve(path, %{})
      :ok = MCPHTTPServer.handler(server, fn _ -> json(503, %{"error" => "private"}) end)
      tools = Embeddings.tools([{:result_store, store}, {operation, [model: provider] ++ opts}])
      model = %Test{script: [request], usage: %Usage{input_tokens: 1, output_tokens: 1}}
      agent = ExAgent.new(model: model, tools: tools)

      assert {:error,
              %RunError{
                reason: {:tool_execution_failed, ^name, :result_unconfirmed},
                partial: partial
              }} = ExAgent.run(agent, "search")

      assert partial.usage_status == :partial
      assert %Usage{input_tokens: 1, output_tokens: 1} = partial.usage

      assert %{"input" => "partial", "output" => "partial"} =
               partial.usage.accounting["availability"]

      assert [%ToolReturn{status: :unknown, usage: %Usage{} = report}] = tool_returns(partial)

      assert %{"input" => "unavailable", "output" => "unavailable"} =
               report.accounting["availability"]

      if operation == :rerank do
        assert partial.usage.units["rerank_search_units"] == Usage.unavailable_unit()
      end

      assert [_one] = MCPHTTPServer.journal(server)
    end
  end

  test "HTTP 429 cools down embeddings with a provider hint and rerank with a default" do
    {server, opts} = serve("", %{})
    name = {:via, Registry, {ExAgent.Test.ReqTransport.Registry, make_ref()}}

    quota =
      start_supervised!(
        {RateLimiter,
         name: name,
         limits: %{"openai" => [concurrency: 1], "cohere" => [concurrency: 1]},
         clock: fn -> 0 end}
      )

    :ok =
      MCPHTTPServer.handler(server, fn
        %{path: "/embeddings"} -> {429, [{"retry-after", "3"}], ""}
        %{path: "/v2/rerank"} -> {429, [], ""}
      end)

    opts = [rate_limiter: quota] ++ opts

    assert {:error, %Error{reason: :provider_rejected, status: 429}} =
             Embeddings.embed(@openai, "one", opts)

    assert {:error, %Error{reason: {:rate_limited, "openai", 3_000}}} =
             Embeddings.embed(@openai, "two", opts)

    assert {:error, %Error{reason: :provider_rejected, status: 429}} =
             Embeddings.rerank(@cohere, "one", ["doc"], opts)

    assert {:error, %Error{reason: {:rate_limited, "cohere", 1_000}}} =
             Embeddings.rerank(@cohere, "two", ["doc"], opts)

    assert Enum.map(MCPHTTPServer.journal(server), & &1.path) == ["/embeddings", "/v2/rerank"]
  end

  test "the owner guard retires the stock request worker when the caller dies" do
    owner = self()

    adapter = fn _request ->
      send(owner, {:embedding_worker, self()})
      Process.sleep(:infinity)
    end

    caller =
      spawn(fn ->
        Embeddings.embed(@openai, "one",
          timeout: 20_000,
          req_llm: [api_key: "offline-only", req_http_options: [adapter: adapter]]
        )
      end)

    on_exit(fn -> Process.exit(caller, :kill) end)
    assert_receive {:embedding_worker, worker}, 4_000
    monitor = Process.monitor(worker)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, 2_000
  end

  test "sync and stream tools deliver scoped references and count their usage once" do
    {embed_server, embed_opts} = serve("/v1", embedding(%{"prompt_tokens" => 200}))
    {rerank_server, rerank_opts} = serve("", ranks(1))
    store = {ResultStore.ETS, start_supervised!({ResultStore.ETS, []})}

    tools =
      Embeddings.tools(
        result_store: store,
        embed: [model: @openai] ++ embed_opts,
        rerank: [model: @cohere] ++ rerank_opts
      )

    agent =
      ExAgent.new(
        model: %Test{script: [call("embed_texts", %{"texts" => ["one"]}), rerank_call(), "done"]},
        tools: tools
      )

    assert {:ok, sync} = ExAgent.run(agent, "search")
    assert {:result, stream} = agent |> ExAgent.run_stream("search") |> Enum.at(-1)

    for result <- [sync, stream] do
      assert result.request_count == 3
      assert result.usage.units["rerank_search_units"]["value"] == 1

      assert [
               %ToolReturn{content: %{"ref" => embed}, usage: %{input_tokens: 200}},
               %ToolReturn{content: %{"ref" => rank}, usage: rank_usage}
             ] = tool_returns(result)

      assert rank_usage.units["rerank_search_units"]["value"] == 1

      assert {:ok, %{"version" => 1, "result" => %{"vectors" => [[0.25]]}}} =
               Embeddings.fetch(store, result.run_id, embed)

      assert {:ok, %{"version" => 1, "result" => %{"results" => [%{"index" => 1} | _]}}} =
               Embeddings.fetch(store, result.run_id, rank)

      assert {:error, :expired} = Embeddings.fetch(store, Run.new_id("other"), embed)
    end

    assert [_, _] = MCPHTTPServer.journal(embed_server)
    assert [_, _] = MCPHTTPServer.journal(rerank_server)
  end

  test "strict token limits refuse normalized embedding and rerank usage before HTTP or a spend hold" do
    {embed_server, embed_opts} =
      serve("/v1", %{
        "data" => [%{"index" => 0, "embedding" => [0.25]}],
        "usage" => %{"prompt_tokens" => 7}
      })

    {rerank_server, rerank_opts} = serve("", ranks(1))
    store = {ResultStore.ETS, start_supervised!({ResultStore.ETS, []})}
    usage = %Usage{input_tokens: 1, output_tokens: 1}
    budget = spend(:ok, 0.5)

    tools =
      Embeddings.tools(
        result_store: store,
        embed: [model: @openai, spend_budget: budget] ++ embed_opts,
        rerank: [model: @cohere, spend_budget: budget] ++ rerank_opts
      )

    limits = %UsageLimits{request_limit: 3, input_tokens_limit: 1000}

    embed = call("embed_texts", %{"texts" => ["one"]})

    for {call, server} <- [{embed, embed_server}, {rerank_call(), rerank_server}] do
      agent = ExAgent.new(model: %Test{script: [call, "done"], usage: usage}, tools: tools)
      name = hd(elem(call, 1)).tool_name

      reason =
        {:tool_execution_failed, name, {:accounting_unavailable, "input", :normalized_only}}

      assert {:error, %RunError{reason: ^reason}} =
               ExAgent.run(agent, "search", usage_limits: limits)

      assert MCPHTTPServer.journal(server) == []
      refute_received {:embedding_hold, _}

      assert {:ok, %{output: "done", usage_status: :partial}} =
               ExAgent.run(agent, "search", usage_limits: %{limits | accounting: :estimated})

      assert [_] = MCPHTTPServer.journal(server)
      assert_received {:embedding_hold, _}
    end
  end

  test "tools use the inherited RPM and budget accounts before any paid request" do
    {server, opts} = serve("", ranks(1))
    store = {ResultStore.ETS, start_supervised!({ResultStore.ETS, []})}
    tool_budget = spend({:deny, :infinity}, 0.9)
    agent_budget = spend(:ok, 0.5)
    limiter = quota(%{"cohere" => [rpm: 1]})

    [tool] =
      Embeddings.tools(
        result_store: store,
        rerank:
          [model: @cohere, spend_budget: tool_budget, price_per_search_unit_cents: 0.125] ++ opts
      )

    agent =
      ExAgent.new(
        model: %Test{script: [rerank_call(), "done"]},
        tools: [tool],
        rate_limiter: limiter,
        spend_budget: agent_budget
      )

    assert {:ok, %{output: "done"}} = ExAgent.run(agent, "search")
    assert_received {:embedding_hold, %{id: id, request_id: "call_v2_" <> _, amount: 500_000}}
    assert_received {:embedding_settlement, ^id, {:priced, 125_000}}
    refute_received {:embedding_hold, %{amount: 900_000}}

    assert {:error, %Error{reason: {:rate_limited, "cohere", _}}} =
             Embeddings.rerank(
               @cohere,
               "query",
               ["first", "second"],
               [rate_limiter: limiter] ++ opts
             )

    assert [_one] = MCPHTTPServer.journal(server)
  end

  for backend <- [:ets, :postgres] do
    @backend backend
    if backend == :postgres, do: @tag(:postgres)

    test "C7 #{@backend}: restores rerank search units and reference without replay" do
      {server, opts} = serve("", ranks(1))
      store = {ResultStore.ETS, start_supervised!({ResultStore.ETS, []})}
      config = continuation(@backend)
      [tool] = Embeddings.tools(result_store: store, rerank: [model: @cohere] ++ opts)
      review = Tool.new(name: "review", requires_approval: true, call: fn _, _ -> "reviewed" end)

      agent =
        ExAgent.new(
          model: %Test{script: [rerank_call(), call("review", %{}), "done"]},
          tools: [tool, review]
        )

      assert {:ok, %{status: :paused} = paused} =
               ExAgent.run(agent, "search", continuation: config)

      assert [%ToolReturn{content: %{"ref" => ref}}] = tool_returns(paused)
      assert {:ok, [pending]} = Continuation.pending(config.store, config.id)

      assert {:ok, %{continuation: ready}} =
               Continuation.decide(config.store, pending, :approve,
                 actor: :host,
                 authorize: fn :host, :approve, _ -> {:ok, "reviewer"} end
               )

      assert {:ok, %{output: "done", usage: %{units: units}}} =
               ExAgent.resume(agent, ready, continuation: config)

      assert units["rerank_search_units"]["value"] == 1
      assert {:ok, %{"operation" => "rerank"}} = Embeddings.fetch(store, paused.run_id, ref)
      assert [_one] = MCPHTTPServer.journal(server)
    end
  end

  test "C7 keeps a lost rerank outcome as an uncertain write and issues no retry" do
    {server, opts} = serve("", ranks(1))
    :ok = MCPHTTPServer.handler(server, fn _ -> :disconnect end)
    store = {ResultStore.ETS, start_supervised!({ResultStore.ETS, []})}
    config = continuation(:ets)
    tools = Embeddings.tools(result_store: store, rerank: [model: @cohere] ++ opts)
    agent = ExAgent.new(model: %Test{script: [rerank_call(), "done"]}, tools: tools)

    assert {:error,
            %RunError{reason: {:tool_execution_failed, "rerank_documents", :result_unconfirmed}}} =
             ExAgent.run(agent, "search", continuation: config)

    assert {:ok, %{status: :uncertain, effects: effects}} =
             Continuation.get(config.store, config.id)

    assert [%{kind: :tool, status: :unknown, state: :uncertain, effect: :write}] =
             Enum.filter(effects, &(&1.kind == :tool))

    assert [_one] = MCPHTTPServer.journal(server)
  end

  defp spend(reply, cents \\ 0.5),
    do: Budget.new(adapter: {SpendProbe, {self(), reply}}, reservation_cents: cents)

  defp quota(limits) do
    name = {:via, Registry, {ExAgent.Test.ReqTransport.Registry, make_ref()}}
    start_supervised!({RateLimiter, name: name, limits: limits, clock: fn -> 0 end})
  end

  defp rerank_call,
    do: call("rerank_documents", %{"query" => "query", "documents" => ["first", "second"]})

  defp call(name, args),
    do: {:tool_calls, [%ToolCall{tool_name: name, tool_call_id: name, args: args}]}

  defp tool_returns(result) do
    for message <- result.new_messages, %ToolReturn{} = part <- message.parts, do: part
  end

  defp continuation(backend) do
    {store, durability} = continuation_store(backend)

    %{
      store: store,
      durability: durability,
      id: "embeddings",
      expires_at: nil,
      lease_ms: 60_000,
      definition: %{"id" => "embeddings", "version" => "1"},
      policy: %{"id" => "review", "version" => "1"},
      model_ref: %{"id" => "test", "version" => "1"},
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => i} -> {:ok, %{model | index: i}} end
      }
    }
  end

  defp continuation_store(:ets) do
    name = __MODULE__.Snapshots
    start_supervised!({Store.ETS, name: name})
    {Store.scoped({Store.ETS, name}, "embeddings"), :ephemeral}
  end

  defp continuation_store(:postgres),
    do: {Store.scoped({Store.Postgres, ExAgent.TestRepo}, Run.new_id("embeddings")), :durable}

  defp embedding(usage),
    do: %{"data" => [%{"index" => 0, "embedding" => [0.25]}], "usage" => usage}

  defp ranks(search_units \\ nil) do
    %{
      "results" => [
        %{"index" => 0, "relevance_score" => 0.1},
        %{"index" => 1, "relevance_score" => 0.9}
      ],
      "meta" => %{"billed_units" => %{"search_units" => search_units}}
    }
  end

  test "an embedding with no public token report remains unknown" do
    {server, opts} = serve("/v1beta", %{"embedding" => %{"values" => [0.1, 0.2]}})

    assert {:ok, %{vectors: [[0.1, 0.2]], usage: usage}} =
             Embeddings.embed(@google, "one", opts)

    assert usage.input_tokens == nil
    assert usage.output_tokens == nil
    assert usage.accounting["cost"]["cents"] == nil

    assert [%{path: "/v1beta/models/gemini-embedding-001:embedContent"}] =
             MCPHTTPServer.journal(server)
  end

  test "a stock rerank exposes ordered indices and independently qualified search units" do
    {server, opts} =
      serve("", %{
        "results" => [
          %{"index" => 0, "relevance_score" => 0.1},
          %{"index" => 1, "relevance_score" => 0.9}
        ],
        "meta" => %{"billed_units" => %{"search_units" => 1}}
      })

    assert {:ok, %{results: [%{index: 1}, %{index: 0}], usage: usage}} =
             Embeddings.rerank(@cohere, "query", ["first", "second"], opts)

    assert usage.input_tokens == nil
    assert usage.output_tokens == nil

    assert usage.units["rerank_search_units"] ==
             %{"value" => 1, "availability" => "available", "quality" => "normalized"}

    assert [%{path: "/v2/rerank", json: %{"query" => "query"}}] =
             MCPHTTPServer.journal(server)
  end

  defp serve(path, body) do
    server =
      start_supervised!({MCPHTTPServer, owner: self(), handler: fn _ -> json(200, body) end},
        id: make_ref()
      )

    url = String.replace_suffix(MCPHTTPServer.url(server), "/mcp", path)
    {server, [req_llm: [api_key: "offline-only", base_url: url]]}
  end

  defp json(status, body),
    do: {status, [{"content-type", "application/json"}], Jason.encode!(body)}
end
