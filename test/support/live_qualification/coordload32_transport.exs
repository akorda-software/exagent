defmodule G3.CoordLoad.Transport do
  alias G3.Stress32.Transport, as: Ledger
  alias ExAgent.{Models.ReqLLM, UsageLimits}
  @pool G3.CoordLoad.Finch

  def agent(ctx, tag, answer, opts \\ []) do
    phase = opts[:phase]

    model =
      ReqLLM.new(
        model: Ledger.spec(),
        api_key: if(ctx.live, do: System.fetch_env!("ANTHROPIC_API_KEY"), else: "offline"),
        reasoning_mode: :disabled,
        prompt_cache: false,
        total_timeout: 60_000,
        http_options: [adapter: &dispatch(&1, ctx, tag, answer, phase)]
      )

    ExAgent.new(
      model: model,
      tools: opts[:tools] || [],
      instructions: opts[:instructions] || "Return only the requested value.",
      model_settings: [max_tokens: 96],
      output_retries: 0,
      max_steps: 2,
      usage_limits: %UsageLimits{request_limit: 1, tool_calls_limit: 1}
    )
  end

  def gate(ctx, tag, phase) do
    send(ctx.owner, {:gate, tag, phase, self()})

    receive do
      {:proceed, ^tag} -> :ok
    after
      60_000 -> raise "unreleased boundary #{phase}"
    end
  end

  def count(table, key), do: :ets.lookup_element(table, key, 2, 0)
  def bump(table, key), do: :ets.update_counter(table, key, {2, 1}, {key, 0})

  # Finch emits these events synchronously from the HTTP/1 request owner.
  # Only synthetic tags, monotonic times and totals enter the receipts.
  def event([:finch, event, stage], _, %{name: @pool}, _) do
    case Process.get(:coordload_request) do
      {ctx, tag, phase} ->
        :ets.insert(ctx.table, {{event, stage, tag}, System.monotonic_time(:microsecond)})

        if {event, stage, phase} == {:recv, :start, :await_response},
          do: gate(ctx, tag, phase)

      nil ->
        :ok
    end
  end

  def event(_, _, _, _), do: :ok

  defp dispatch(req, ctx, tag, answer, phase) do
    true =
      req.method == :post and URI.to_string(req.url) == "https://api.anthropic.com/v1/messages"

    if phase == :before_send, do: gate(ctx, tag, phase)
    body = IO.iodata_to_binary(req.body)
    true = bump(ctx.table, {:attempt, tag}) == 1
    {sent, hash} = Ledger.admit(ctx, tag, body)
    started = System.monotonic_time(:microsecond)
    Process.put(:coordload_request, {ctx, tag, phase})

    try do
      {_, response} =
        result =
        if ctx.live do
          # A new one-shot connection per cancellation makes its retirement
          # visible even after a completed first model turn in the tool case.
          req = Req.Request.put_option(req, :finch, name: @pool)
          req = if phase, do: Req.Request.put_header(req, "connection", "close"), else: req

          req =
            if phase == :during_send do
              <<first::binary-size(32), tail::binary>> = body

              stream =
                Stream.map([first, tail], fn chunk ->
                  if chunk == tail, do: gate(ctx, tag, phase)
                  chunk
                end)

              %{req | body: stream}
            else
              req
            end

          Req.Finch.run(req)
        else
          event([:finch, :send, :start], %{}, %{name: @pool}, nil)
          if phase == :during_send, do: gate(ctx, tag, phase)
          event([:finch, :recv, :start], %{}, %{name: @pool}, nil)
          Process.sleep(40)
          reply = fixture(req, ctx, tag, sent, answer)
          event([:finch, :recv, :stop], %{}, %{name: @pool}, nil)
          reply
        end

      fields =
        case response do
          %Req.Response{status: status} ->
            {_, decoded} = Req.Steps.decompress_body({req, response})

            usage =
              case Jason.decode(decoded.body) do
                {:ok, %{"usage" => u}} -> u
                _ -> %{}
              end

            %{
              status: status,
              input: usage["input_tokens"],
              output: usage["output_tokens"],
              read: usage["cache_read_input_tokens"],
              write: usage["cache_creation_input_tokens"]
            }

          error ->
            %{transport_error: inspect(error.__struct__)}
        end

      Ledger.settle(
        ctx,
        tag,
        hash,
        Map.merge(fields, %{
          elapsed_ms: (System.monotonic_time(:microsecond) - started) / 1000,
          nano_usd: Ledger.price(fields)
        })
      )

      result
    after
      Process.delete(:coordload_request)
    end
  end

  defp fixture(req, %{name: :fanout_64}, tag, _, _) when tag in ["fan-7", "fan-42"] do
    {code, type} =
      if tag == "fan-7", do: {429, "rate_limit_error"}, else: {529, "overloaded_error"}

    {req,
     Req.Response.new(
       status: code,
       headers: [{"content-type", "application/json"}],
       body: Jason.encode!(%{type: "error", error: %{type: type, message: "Synthetic refusal"}})
     )}
  end

  defp fixture(req, _, _, sent, answer), do: G3.Coord32.Transport.fixture(req, sent, 1, answer)

  def sockets do
    inet = for port <- :erlang.ports(), {:ok, {_, 443}} <- [:inet.peername(port)], do: port

    sockets =
      for s <- :socket.which_sockets(), {:ok, %{port: 443}} <- [:socket.peername(s)], do: s

    MapSet.new(inet ++ sockets)
  end
end
