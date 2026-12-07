defmodule G3.Stress32.Transport do
  alias ExAgent.Models.ReqLLM, as: Model
  @model "claude-haiku-5-5"
  @missing "claude-stress32-absent"
  @rates %{input: 100, output: 500, write: 125, read: 10}
  # Rates in nano-USD per token. Reserve one token per wire byte plus a
  # protocol allowance, all at the most expensive input rate (5-minute cache).
  def rates, do: @rates
  def model, do: @model
  def missing, do: @missing
  def blocked, do: :persistent_term.get({__MODULE__, :blocked}, nil)
  def spec, do: "anthropic:" <> @model

  def allowance(bytes, tokens) do
    inputs = min(bytes + 4096, 1_000_000)
    tier(inputs) * (inputs * @rates.write + tokens * @rates.output)
  end

  defp tier(n) when n > 100_000, do: 5
  defp tier(_), do: 1
  def usd(nano), do: Decimal.div(nano, 1_000_000_000) |> Decimal.to_string(:normal)

  def write(dir, file, value) do
    path = Path.join(dir, file)
    File.write!(path <> ".tmp", Jason.encode!(value, pretty: true) <> "\n")
    File.rename!(path <> ".tmp", path)
  end

  def open(dir, name, limits, live) do
    {:ok, ledger} = Agent.start_link(fn -> [] end)
    ctx = %{dir: dir, name: name, limits: limits, live: live, ledger: ledger}
    persist(ctx, [])
    ctx
  end

  def calls(ctx), do: Agent.get(ctx.ledger, & &1)
  def calls(ctx, tag), do: Enum.filter(calls(ctx), &(&1.tag == tag))
  defp persist(ctx, calls), do: write(ctx.dir, "#{ctx.name}-ledger.json", calls)

  def build(ctx, tag, opts \\ []) do
    api_key =
      cond do
        opts[:key] -> opts[:key]
        ctx.live -> System.fetch_env!("ANTHROPIC_API_KEY")
        true -> "offline"
      end

    http = [receive_timeout: 120_000]
    http = if opts[:base_url], do: http, else: [adapter: &dispatch(&1, ctx, tag)] ++ http

    Model.new(
      model: opts[:model] || spec(),
      api_key: api_key,
      base_url: opts[:base_url],
      reasoning_mode: if(opts[:thinking], do: :enabled, else: :disabled),
      reasoning_effort: if(opts[:thinking], do: "high"),
      prompt_cache: opts[:cache] || false,
      total_timeout: 150_000,
      http_options: http
    )
  end

  def digest(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  def signed(blocks) do
    for %{"type" => t} = part <- List.wrap(blocks),
        t in ["thinking", "redacted_thinking"],
        signature = part["signature"] || part["data"],
        is_binary(signature) and byte_size(signature) > 0,
        do: digest(signature)
  end

  def admit(ctx, tag, body) do
    if blocked(), do: raise("provider unavailable")
    {cap, byte_limit, token_limit} = ctx.limits
    true = byte_size(body) <= byte_limit
    sent = Jason.decode!(body)
    model = if tag == "missing", do: @missing, else: @model
    true = sent["model"] == model
    true = sent["max_tokens"] in 1..token_limit
    true = sent["inference_geo"] in [nil, "global"]
    hash = digest(body)
    messages = sent["messages"]
    parts = for %{"content" => c} <- messages, is_list(c), p <- c, do: p
    last = List.last(messages)["content"] |> List.wrap()

    call = %{
      tag: tag,
      hash: hash,
      bytes: byte_size(body),
      max_tokens: sent["max_tokens"],
      messages: length(messages),
      sent_signatures: signed(parts),
      adaptive_high:
        get_in(sent, ["thinking", "type"]) == "adaptive" and
          get_in(sent, ["output_config", "effort"]) == "high",
      result_ids: for(%{"type" => "tool_result", "tool_use_id" => id} <- last, do: id),
      stream: sent["stream"] == true,
      status: nil,
      input: nil,
      output: nil,
      read: nil,
      write: nil,
      nano_usd: nil,
      received_signatures: [],
      tool_ids: [],
      elapsed_ms: nil
    }

    accepted =
      Agent.get_and_update(ctx.ledger, fn calls ->
        if length(calls) >= cap or Enum.any?(calls, &(&1.tag == tag and &1.hash == hash)) do
          {false, calls}
        else
          next = calls ++ [call]
          persist(ctx, next)
          {true, next}
        end
      end)

    unless accepted, do: raise("duplicate request or exhausted admission")
    {sent, hash}
  end

  def settle(ctx, tag, hash, fields) do
    Agent.update(ctx.ledger, fn calls ->
      next =
        Enum.map(calls, fn c ->
          if c.tag == tag and c.hash == hash, do: Map.merge(c, fields), else: c
        end)

      persist(ctx, next)
      next
    end)
  end

  def price(%{input: i, output: o, read: r, write: w})
      when is_integer(i) and is_integer(o) and is_integer(r) and is_integer(w),
      do:
        tier(i + r + w) *
          (i * @rates.input + o * @rates.output + r * @rates.read + w * @rates.write)

  def price(_), do: nil

  defp dispatch(req, ctx, tag) do
    true =
      req.method == :post and URI.to_string(req.url) == "https://api.anthropic.com/v1/messages"

    started = System.monotonic_time(:millisecond)
    {sent, hash} = admit(ctx, tag, IO.iodata_to_binary(req.body))

    {_, response} =
      result =
      if ctx.live do
        Req.Finch.run(req)
      else
        {status, payload} = apply(G3.Stress32.Fixture, :reply, [ctx.name, tag, sent])

        {req,
         Req.Response.new(
           status: status,
           headers: [{"content-type", "application/json"}],
           body: Jason.encode!(payload)
         )}
      end

    fields =
      if match?(%Req.Response{}, response) do
        {_, decoded} = Req.Steps.decompress_body({req, response})

        payload =
          if is_map(decoded.body) do
            decoded.body
          else
            case Jason.decode(decoded.body) do
              {:ok, p} when is_map(p) -> p
              _ -> %{}
            end
          end

        u = payload["usage"] || %{}
        parts = payload["content"] || []

        %{
          status: response.status,
          input: u["input_tokens"],
          output: u["output_tokens"],
          read: u["cache_read_input_tokens"],
          write: u["cache_creation_input_tokens"],
          received_signatures: signed(parts),
          tool_ids: for(%{"type" => "tool_use", "id" => id} <- parts, do: id)
        }
      else
        %{transport_error: inspect(response.__struct__)}
      end

    if ctx.live and
         (Map.has_key?(fields, :transport_error) or
            (tag != "invalid_key" and fields[:status] in [401, 403])) do
      :persistent_term.put({__MODULE__, :blocked}, fields[:transport_error] || fields.status)
    end

    settle(
      ctx,
      tag,
      hash,
      Map.merge(fields, %{
        elapsed_ms: System.monotonic_time(:millisecond) - started,
        nano_usd: price(fields)
      })
    )

    result
  end
end
