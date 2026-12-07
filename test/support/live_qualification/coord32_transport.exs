defmodule G3.Coord32.Transport do
  alias ExAgent.{Models.ReqLLM, UsageLimits}
  @model "claude-haiku-5-5"
  @wire_bytes 8192
  @tokens 96
  @reserve "0.01"

  def limits,
    do: %{wire_bytes: @wire_bytes, output_tokens: @tokens, reserve_per_call_usd: @reserve}

  def spec, do: "anthropic:" <> @model
  def reservation(n), do: Decimal.mult(@reserve, n)

  def write(dir, file, value) do
    path = Path.join(dir, file)
    File.write!(path <> ".tmp", Jason.encode!(value, pretty: true) <> "\n")
    File.rename!(path <> ".tmp", path)
  end

  def reserve(dir, name, cap, live) do
    {:ok, ledger} =
      Agent.start_link(fn ->
        %{
          case: name,
          live: live,
          cap: cap,
          reserved_usd: Decimal.to_string(reservation(cap)),
          calls: []
        }
      end)

    ctx = %{dir: dir, name: name, ledger: ledger, live: live, owner: self()}
    persist(ctx, state(ctx))
    ctx
  end

  def state(ctx), do: Agent.get(ctx.ledger, & &1)
  defp persist(ctx, state), do: write(ctx.dir, "#{ctx.name}-ledger.json", state)

  def agent(ctx, tag, answer, tools \\ [], instructions \\ "Reply with only the requested value.") do
    model =
      ReqLLM.new(
        model: spec(),
        api_key: if(ctx.live, do: System.fetch_env!("ANTHROPIC_API_KEY"), else: "offline"),
        reasoning_mode: :disabled,
        prompt_cache: false,
        total_timeout: 45_000,
        http_options: [adapter: &dispatch(&1, ctx, tag, answer), receive_timeout: 35_000]
      )

    n = if tools == [], do: 1, else: 2

    ExAgent.new(
      model: model,
      tools: tools,
      instructions: instructions,
      model_settings: [max_tokens: @tokens],
      output_retries: 0,
      max_steps: n,
      usage_limits: %UsageLimits{request_limit: n, tool_calls_limit: length(tools)}
    )
  end

  defp dispatch(request, ctx, tag, answer) do
    body = IO.iodata_to_binary(request.body)
    true = request.method == :post and byte_size(body) <= @wire_bytes

    %URI{
      scheme: "https",
      host: "api.anthropic.com",
      port: 443,
      path: "/v1/messages",
      query: nil,
      userinfo: nil
    } = request.url

    %{"model" => @model, "max_tokens" => @tokens} = sent = Jason.decode!(body)
    true = sent["inference_geo"] in [nil, "global"] and sent["stream"] != true
    # A two-turn tool exchange has one initial request and one new tool result.
    # The same interaction cannot be dispatched twice, including transport retries.
    round =
      case List.last(sent["messages"]) do
        %{"content" => parts} when is_list(parts) ->
          if Enum.any?(parts, &match?(%{"type" => "tool_result"}, &1)), do: 2, else: 1

        _ ->
          1
      end

    call = %{
      tag: tag,
      round: round,
      bytes: byte_size(body),
      status: nil,
      input_tokens: nil,
      output_tokens: nil,
      cache_read: nil,
      cache_write: nil,
      usd: nil
    }

    admitted =
      Agent.get_and_update(ctx.ledger, fn state ->
        busy = Enum.any?(state.calls, &is_nil(&1.status))
        duplicate = Enum.any?(state.calls, &(&1.tag == tag and &1.round == round))

        if busy or duplicate or length(state.calls) >= state.cap do
          {false, state}
        else
          next = %{state | calls: state.calls ++ [call]}
          persist(ctx, next)
          {true, next}
        end
      end)

    true = admitted

    {_, response} =
      result =
      if ctx.live do
        Req.Finch.run(request)
      else
        if ctx.name == :job_cancel_inflight, do: barrier(ctx.owner)
        fixture(request, sent, round, answer)
      end

    if match?(%Req.Response{}, response) do
      {_, decoded} = Req.Steps.decompress_body({request, response})
      payload = if is_map(decoded.body), do: decoded.body, else: Jason.decode!(decoded.body)
      usage = payload["usage"] || %{}

      observed = %{
        call
        | status: response.status,
          input_tokens: usage["input_tokens"],
          output_tokens: usage["output_tokens"],
          cache_read: usage["cache_read_input_tokens"],
          cache_write: usage["cache_creation_input_tokens"]
      }

      observed = %{observed | usd: price(observed)}

      Agent.update(ctx.ledger, fn state ->
        next = %{state | calls: List.replace_at(state.calls, -1, observed)}
        persist(ctx, next)
        next
      end)
    end

    result
  end

  defp price(%{status: 200, input_tokens: i, output_tokens: o, cache_read: r, cache_write: 0})
       when is_integer(i) and i >= 0 and is_integer(o) and o >= 0 and is_integer(r) and r >= 0 and
              i + r <= 100_000 do
    Decimal.add(Decimal.mult(i, "0.10"), Decimal.mult(o, "0.50"))
    |> Decimal.add(Decimal.mult(r, "0.01"))
    |> Decimal.div(1_000_000)
    |> Decimal.to_string(:normal)
  end

  defp price(_), do: nil

  # For cancellation only, stop at Finch's post-send/pre-read event. Killing the
  # owning task must release this barrier without consuming the provider reply.
  def waiting(
        _,
        _,
        %{request: %Finch.Request{host: "api.anthropic.com", path: "/v1/messages"}},
        owner
      ),
      do: barrier(owner)

  def waiting(_, _, _, _), do: :ok

  defp barrier(owner) do
    send(owner, {:awaiting_response, self()})

    receive do
      :release_response -> :ok
    after
      20_000 -> raise "response barrier expired"
    end
  end

  @doc false
  def fixture(request, sent, round, answer) do
    {reason, parts} =
      case {sent["tools"], round} do
        {[%{"name" => name}], 1} ->
          {"tool_use",
           [%{type: "tool_use", id: "tool_coord32", name: name, input: %{arguments: %{}}}]}

        _ ->
          {"end_turn", [%{type: "text", text: answer}]}
      end

    payload = %{
      id: "msg_coord32",
      type: "message",
      role: "assistant",
      model: @model,
      content: parts,
      stop_reason: reason,
      stop_sequence: nil,
      usage: %{
        input_tokens: 10,
        output_tokens: 3,
        cache_creation_input_tokens: 0,
        cache_read_input_tokens: 0
      }
    }

    {request,
     Req.Response.new(
       status: 200,
       body: Jason.encode!(payload),
       headers: [{"content-type", "application/json"}]
     )}
  end
end
