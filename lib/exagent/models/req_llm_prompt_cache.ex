defmodule ExAgent.Models.ReqLLMPromptCache do
  @moduledoc false

  # Prompt caching is a cost optimization: it never changes history, tools or
  # continuation binding. OpenRouter forwards explicit `cache_control`
  # breakpoints (Anthropic/Gemini routes); OpenAI caches automatically and
  # accepts a stable routing key and an API-specific TTL. Anthropic uses
  # stock ReqLLM's breakpoints on the last tool, the last system block and
  # the newest message.

  @ttls ["5m", "1h"]
  @openai_ttls ["30m", "12h"]

  @doc "Validates the `:prompt_cache` option for the resolved provider before IO."
  def resolve!(disabled, _provider, _profile) when disabled in [nil, false], do: nil
  def resolve!(true, provider, profile), do: resolve!([], provider, profile)

  def resolve!(opts, :openrouter, _profile) when is_list(opts) do
    allowed!(opts, [:ttl])

    case opts[:ttl] do
      nil -> %{cache_control: %{type: "ephemeral"}}
      ttl when ttl in @ttls -> %{cache_control: %{type: "ephemeral", ttl: ttl}}
      _ -> fail!({:invalid_option, :prompt_cache})
    end
  end

  def resolve!(opts, :anthropic, _profile) when is_list(opts) do
    allowed!(opts, [:ttl])
    base = [anthropic_prompt_cache: true, anthropic_cache_messages: true]

    case opts[:ttl] do
      nil -> %{provider_options: base}
      ttl when ttl in @ttls -> %{provider_options: base ++ [anthropic_prompt_cache_ttl: ttl]}
      _ -> fail!({:invalid_option, :prompt_cache})
    end
  end

  def resolve!(opts, :openai, profile) when is_list(opts) do
    allowed!(opts, [:key, :ttl])

    options =
      case opts[:key] do
        nil -> []
        key when is_binary(key) and byte_size(key) in 1..256 -> [prompt_cache_key: key]
        _ -> fail!({:invalid_option, :prompt_cache})
      end

    case opts[:ttl] do
      nil ->
        %{provider_options: options}

      ttl when ttl in @openai_ttls and (ttl == "30m" or profile == :openai_responses_v1) ->
        %{
          provider_options:
            Keyword.put(options, :prompt_cache_options, %{mode: "implicit", ttl: ttl}),
          pricing_context: %{cache_ttl: ttl}
        }

      _ ->
        fail!({:invalid_option, :prompt_cache})
    end
  end

  def resolve!(opts, _provider, _profile) when is_list(opts),
    do: fail!({:unsupported, :prompt_cache})

  def resolve!(_, _, _), do: fail!({:invalid_option, :prompt_cache})

  @doc "Adds stock cache options and a known request policy to the pricing context."
  def put_options(opts, %{provider_options: cache, pricing_context: context}),
    do: opts |> merge(cache) |> Keyword.put(:pricing_context, context)

  def put_options(opts, %{provider_options: cache}), do: merge(opts, cache)
  def put_options(opts, _cache), do: opts

  defp merge(opts, cache),
    do: Keyword.update(opts, :provider_options, cache, &Keyword.merge(&1, cache))

  @doc """
  Marks the last system message and the newest message, so each request reuses
  the prefix cached by the previous one.
  """
  def put_breakpoints(%{messages: messages} = context, %{cache_control: control}) do
    system = messages |> Enum.reverse() |> Enum.find_index(&(&1.role == :system))

    marks =
      Enum.uniq(List.wrap(system && length(messages) - 1 - system) ++ [length(messages) - 1])

    messages =
      Enum.reduce(marks, messages, fn index, acc ->
        List.update_at(acc, index, &mark(&1, control))
      end)

    %{context | messages: messages}
  end

  def put_breakpoints(context, _cache), do: context

  defp mark(%{content: [_ | _] = parts} = message, control) do
    parts =
      List.update_at(parts, -1, fn part ->
        %{part | metadata: Map.put(part.metadata || %{}, :cache_control, control)}
      end)

    %{message | content: parts}
  end

  defp mark(message, _control), do: message

  defp allowed!(opts, keys) do
    unless Keyword.keyword?(opts) and Keyword.keys(opts) == Enum.uniq(Keyword.keys(opts)) and
             Enum.all?(Keyword.keys(opts), &(&1 in keys)),
           do: fail!({:unsupported_options, :prompt_cache})
  end

  defp fail!(reason), do: throw({:req_llm_adapter, reason})
end
