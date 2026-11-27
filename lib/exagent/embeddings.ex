defmodule ExAgent.Embeddings do
  @moduledoc stability: :candidate
  @moduledoc """
  Buffered embeddings and document reranking through stock ReqLLM.

  **Stability — Candidate.**

  Each call dispatches at most one provider request. Use `:max_items`
  (64, up to 1000), `:max_input_bytes` (1 MiB of UTF-8), `:max_output_bytes`
  (4 MiB after decoding), and `:timeout` (30,000 ms, including admission).
  Input bounds apply across the batch and include the rerank query.
  Stock ReqLLM can allocate the provider response before these output checks.

  Use `:rate_limiter` for provider or model quota. A matching TPM bucket
  requires a positive host reservation in `:estimated_tokens`. The limiter
  retains that reservation, while the returned usage reflects stock evidence.
  HTTP 429 cools down the selected bucket using a positive provider hint or
  one second by default.
  Use `:spend_budget` to reserve cents. A request with a complete estimated
  price settles the reserve. Missing or partial prices keep the hold for
  reconciliation. Set `:price_per_token_cents` to price the input tokens
  reported for an embedding. Rerank takes `:price_per_search_unit_cents`
  for reported search units.

  Provider settings such as `:dimensions`, `:encoding_format`, `:top_n`,
  `:api_key` and `:base_url` go in `:req_llm`. ExAgent sets the deadline,
  disables retries and redirects and requests payload-free stock telemetry.
  Pass `:observability` for native OTel or inherit it in tools.
  """

  alias ExAgent.{CallTimeout, Options, Run, Tool}
  alias ExAgent.Embeddings.{Config, Embedding, Error, Reranking, Result}
  alias ExAgent.Observability.OpenTelemetry
  alias ExAgent.Run.BufferedRequest
  alias ExAgent.Tool.ResultStore

  @operations [:embed, :rerank]
  @type operation :: :embed | :rerank

  @doc """
  Embed one text or a batch. The result contains a vector list even for one text.

      {:ok, %{vectors: [vector], usage: usage}} =
        ExAgent.Embeddings.embed("openai:text-embedding-3-small", "a green lantern")
  """
  @spec embed(ReqLLM.model_input(), String.t() | [String.t()], keyword()) ::
          {:ok, Embedding.t()} | {:error, Error.t()}
  def embed(model, text, opts \\ []), do: call(:embed, model, text, opts)

  @doc """
  Rank documents against a query. Each result refers to the index in the
  supplied document list. Hosts can set `:top_n` in `:req_llm`.
  """
  @spec rerank(ReqLLM.model_input(), String.t(), [String.t()], keyword()) ::
          {:ok, Reranking.t()} | {:error, Error.t()}
  def rerank(model, query, documents, opts \\ []),
    do: call(:rerank, model, {query, documents}, opts)

  @doc """
  Build the configured `embed_texts` and `rerank_documents` tools. Each
  operation takes the direct-call options plus `:model`. Tool arguments
  are `texts` for embedding and `query` with `documents` for rerank. The
  host supplies a `:result_store` and can set `:requires_approval`.

  The tools return `"ref"` and `"bytes"` scoped to the originating run.
  They use the run's quota and spend account when present. Usage contributes
  once through the tool outcome. An ambiguous dispatch uses the normal
  continuation reconciliation flow for a write effect, including its
  possible charge. Keep provider and store bindings with the continuation
  definition.
  """
  @spec tools(keyword()) :: [Tool.t()]
  def tools(opts) do
    label = "Embeddings tools"

    opts =
      Options.validate!(
        opts,
        label,
        @operations ++ [:result_store, requires_approval: false],
        [:result_store]
      )

    store = opts[:result_store]
    approval? = opts[:requires_approval]
    Options.check!(ResultStore.valid?(store), label, :result_store, "a Tool.ResultStore tuple")
    Options.check!(is_boolean(approval?), label, :requires_approval, "a boolean")

    for operation <- @operations, Keyword.has_key?(opts, operation) do
      operation_opts = opts[operation]
      Options.check!(Keyword.keyword?(operation_opts), label, operation, "a keyword list")
      {model, operation_opts} = Keyword.pop_first(operation_opts, :model)
      config = Config.new!(operation, model, operation_opts)
      build_tool(config, store, approval?)
    end
  end

  @doc """
  Read a tool result in the originating run's scope. The version 1 envelope
  contains `"operation"` and a `"result"` with `"vectors"` or `"results"`.
  """
  @spec fetch(ResultStore.t(), ResultStore.scope(), ResultStore.ref_id()) ::
          {:ok, map()} | {:error, :expired | :unavailable | :invalid_embedding_reference}
  def fetch(store, run_id, ref) do
    Options.check!(
      ResultStore.valid?(store),
      "Embeddings",
      :result_store,
      "a Tool.ResultStore tuple"
    )

    with {:ok, encoded} <- ResultStore.read(store, run_id, ref) do
      case Jason.decode(encoded) do
        {:ok,
         %{"version" => 1, "operation" => "embed", "result" => %{"vectors" => vectors}} = data}
        when is_list(vectors) and map_size(data) == 3 ->
          {:ok, data}

        {:ok,
         %{"version" => 1, "operation" => "rerank", "result" => %{"results" => results}} = data}
        when is_list(results) and map_size(data) == 3 ->
          {:ok, data}

        _ ->
          {:error, :invalid_embedding_reference}
      end
    end
  end

  defp call(operation, model, value, opts) do
    config = Config.new!(operation, model, opts)
    execute(config, value, CallTimeout.deadline(config.timeout), nil)
  end

  defp execute(config, value, deadline, ctx) do
    operation = config.operation
    kind = if operation == :embed, do: :embeddings, else: :rerank

    with {:ok, input} <- input(config, value),
         :ok <- validate_model(config) do
      observation = %{
        family: :embeddings,
        kind: kind,
        operation: kind,
        metadata: %{input_items: input.count},
        attributes: request_attributes(config)
      }

      BufferedRequest.execute(config, deadline, ctx, observation, fn admitted, timeout ->
        dispatch(admitted, input, timeout)
      end)
    end
    |> case do
      {:error, %Error{}} = failure -> failure
      {:error, :result_unconfirmed} -> error(operation, :quota_admission_unconfirmed)
      {:error, reason} -> error(operation, reason)
      outcome -> outcome
    end
  end

  defp validate_model(config) do
    validator = if config.operation == :embed, do: ReqLLM.Embedding, else: ReqLLM.Rerank

    case validator.validate_model(config.model) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, :unsupported_model}
    end
  end

  defp input(%{operation: :embed, max_input_bytes: bytes}, text) when is_binary(text) do
    with {:ok, _} <- text_bytes(text, bytes), do: {:ok, %{text: text, count: 1}}
  end

  defp input(%{operation: :embed} = config, texts) do
    with {:ok, count} <- text_count(texts, config.max_input_bytes, config.max_items, 0),
         do: {:ok, %{text: texts, count: count}}
  end

  defp input(%{operation: :rerank} = config, {query, documents}) do
    with {:ok, bytes_left} <- text_bytes(query, config.max_input_bytes),
         {:ok, count} <- text_count(documents, bytes_left, config.max_items, 0) do
      {:ok, %{query: query, documents: documents, count: count}}
    end
  end

  defp text_count([], _, _, count) when count > 0, do: {:ok, count}
  defp text_count([_ | _], _, max, count) when count == max, do: {:error, :input_limit}

  defp text_count([text | rest], remaining, max, count) do
    with {:ok, remaining} <- text_bytes(text, remaining),
         do: text_count(rest, remaining, max, count + 1)
  end

  defp text_count(_, _, _, _), do: {:error, :invalid_input}

  defp text_bytes(text, max) when is_binary(text) and byte_size(text) > max,
    do: {:error, :input_limit}

  defp text_bytes(text, max) when is_binary(text) and text != "" do
    if String.valid?(text), do: {:ok, max - byte_size(text)}, else: {:error, :invalid_input}
  end

  defp text_bytes(_, _), do: {:error, :invalid_input}

  defp request_attributes(config) do
    req = config.req_llm

    uri =
      req[:req_http_options][:url] || req[:base_url] || config.model.base_url ||
        default_url(config.model.provider)

    server =
      case if(is_binary(uri) or is_struct(uri, URI), do: URI.parse(uri)) do
        %URI{host: host, port: port} when is_binary(host) and is_integer(port) ->
          case OpenTelemetry.label(host) do
            nil -> %{}
            label -> %{"server.address" => label, "server.port" => port}
          end

        _ ->
          %{}
      end

    if config.operation == :embed do
      provider = req[:provider_options]
      encoding = provider[:encoding_format] || req[:encoding_format]
      dimensions = req[:dimensions] || provider[:dimensions]

      Map.merge(server, %{
        "gen_ai.embeddings.dimension.count" =>
          if(is_integer(dimensions) and dimensions > 0, do: dimensions),
        "gen_ai.request.encoding_formats" => if(encoding in ["float", "base64"], do: [encoding])
      })
    else
      server
    end
  end

  defp default_url(provider) do
    with {:ok, module} <- ReqLLM.provider(provider),
         true <- function_exported?(module, :default_base_url, 0) do
      module.default_base_url()
    else
      _ -> nil
    end
  end

  defp dispatch(config, input, timeout) do
    operation = config.operation

    {reply, cooldown} =
      BufferedRequest.run_stock(config, timeout, &stock(operation, config.model, input, &1))

    result =
      case reply do
        {:ok, result} ->
          case Result.project(config, result, input) do
            {:ok, _} = result -> result
            {:error, reason, usage} -> error(operation, reason, usage)
          end

        {:error, reason} ->
          {reason, status} = BufferedRequest.stock_error(reason)
          error(operation, reason, nil, status)
      end

    {result, cooldown}
  end

  defp stock(:embed, model, input, opts),
    do: ReqLLM.embed(model, input.text, Keyword.put(opts, :return_usage, true))

  defp stock(:rerank, model, input, opts) do
    ReqLLM.rerank(
      model,
      [query: input.query, documents: input.documents, batch_size: input.count] ++ opts
    )
  end

  defp error(operation, reason, usage \\ nil, status \\ nil) do
    {:error,
     %Error{
       operation: operation,
       reason: reason,
       usage: usage || Result.unknown(operation),
       status: status
     }}
  end

  defp build_tool(config, store, approval?) do
    text = %{"type" => "string", "minLength" => 1, "maxLength" => config.max_input_bytes}
    texts = %{"type" => "array", "items" => text, "minItems" => 1, "maxItems" => config.max_items}
    {name, description, properties} = tool_spec(config.operation, text, texts)

    Tool.new(
      name: name,
      description: description,
      requires_approval: approval?,
      effect: :write,
      max_retries: 0,
      parameters_json_schema: %{
        "type" => "object",
        "properties" => properties,
        "required" => Map.keys(properties),
        "additionalProperties" => false
      },
      call: Tool.JSON.with_string_keys(fn ctx, args -> run_tool(config, store, ctx, args) end)
    )
  end

  defp tool_spec(:embed, _, texts),
    do: {"embed_texts", "Embed texts and store their vectors.", %{"texts" => texts}}

  defp tool_spec(:rerank, text, texts) do
    {"rerank_documents", "Rank documents for a query and store their indices and scores.",
     %{"query" => text, "documents" => texts}}
  end

  defp tool_input(:embed, args), do: Map.fetch!(args, "texts")
  defp tool_input(:rerank, args), do: {Map.fetch!(args, "query"), Map.fetch!(args, "documents")}

  defp run_tool(config, store, ctx, args) do
    deadline =
      min(ctx.deadline || :infinity, CallTimeout.deadline(config.timeout))
      |> min(CallTimeout.deadline(Run.ToolBatch.remaining_tool_time()))

    with true <- is_binary(ctx.run_id) and ctx.run_id != "",
         {:ok, result} <- execute(config, tool_input(config.operation, args), deadline, ctx) do
      store_result(config, store, ctx.run_id, result)
    else
      {:error, %Error{reason: :result_unconfirmed, usage: usage}} ->
        {:unknown, :result_unconfirmed, usage}

      {:error, %Error{reason: {:usage_limit_exceeded, :budget_cents, _} = reason}} ->
        {:error, reason}

      {:error, %Error{reason: {:accounting_unavailable, "cost", :budget_unavailable} = reason}} ->
        {:error, reason}

      {:error, %Error{reason: {:accounting_unavailable, _, :normalized_only} = reason}} ->
        {:error, reason}

      {:error, %Error{reason: reason, usage: usage}}
      when reason in [:invalid_response, :output_limit, :provider_rejected] ->
        {:tool_error, "The request ended without a deliverable result. Do not repeat it.", usage}

      _ ->
        {:tool_error, "The embedding or rerank request could not be admitted."}
    end
  end

  defp store_result(config, store, run_id, result) do
    payload = %{
      "version" => 1,
      "operation" => Atom.to_string(config.operation),
      "result" => result |> Map.from_struct() |> Map.delete(:usage)
    }

    with {:ok, encoded} <- Jason.encode_to_iodata(payload),
         bytes = IO.iodata_length(encoded),
         true <- bytes <= config.max_output_bytes,
         {:ok, ref} <- ResultStore.write(store, run_id, IO.iodata_to_binary(encoded)) do
      {:ok, %{"ref" => ref, "bytes" => bytes}, result.usage}
    else
      _ ->
        {:tool_error, "The result could not be retained. Do not repeat the request.",
         result.usage}
    end
  end
end
