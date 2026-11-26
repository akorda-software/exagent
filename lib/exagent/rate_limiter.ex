defmodule ExAgent.RateLimiter do
  @moduledoc """
  A supervised, node-local FIFO admission queue shared by agent definitions.

      {ExAgent.RateLimiter,
       name: MyApp.ModelQuota,
       limits: %{"google" => [rpm: 60, tpm: 100_000, concurrency: 4]}}

  Set `:rate_limiter` on the agent to the same local registered name. Keys are
  provider strings or `{provider, model}` string pairs. A provider uses one
  granularity. Unconfigured keys pass through. Each configured limit is a
  positive integer. The one-minute rolling window rounds expiry up to the next
  second. A TPM estimate uses the request projection and output cap, or the
  configured `:default_output_tokens` estimate (4096) when no cap is set.

  The queue holds at most `:max_queue` waiters per key (default 1024).
  A zero-argument `:clock` can supply monotonic milliseconds for quota time.
  Reservation, authorization and settlement replies share the run deadline
  on the VM monotonic clock. An unused permit expires at that deadline.
  The limiter still applies a dispatched attempt's settlement if it receives
  the report late. Missing terminal usage leaves the estimate charged.
  """
  use GenServer
  alias ExAgent.{CallTimeout, Options, ServerCall}

  @type key :: String.t() | {String.t(), String.t()}
  @window 60_000
  @max_timer_ms 4_294_967_295
  @deadline_error {:error, :deadline_exceeded}
  @pending 0
  @started 1
  @expired 2

  @doc "Builds a supervisor child specification and validates its configuration."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    {name, _} = config!(opts)
    %{id: name, start: {__MODULE__, :start_link, [opts]}}
  end

  @doc "Starts and registers the limiter on the current node."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {name, state} = config!(opts)
    GenServer.start_link(__MODULE__, state, name: name)
  end

  @doc false
  def name?(name), do: is_atom(name) and name not in [nil, false, true, :undefined]

  defp config!(opts) do
    opts =
      Options.validate!(opts, "RateLimiter", [:name, :limits, :clock, :max_queue], [
        :name,
        :limits
      ])

    check!(name?(opts[:name]), :name, "a local registered name")
    limits = opts[:limits]
    check!(is_map(limits) and map_size(limits) > 0, :limits, "a non-empty map")

    buckets =
      Map.new(limits, fn {key, values} ->
        valid =
          case key do
            {provider, model} ->
              label?(provider) and label?(model) and not Map.has_key?(limits, provider)

            provider ->
              label?(provider)
          end

        check!(valid, :limits, "provider strings or disjoint {provider, model} string pairs")

        values =
          Options.validate!(values, "RateLimiter key", [
            :rpm,
            :tpm,
            :concurrency,
            :default_output_tokens
          ])

        check!(
          Enum.any?([:rpm, :tpm, :concurrency], &values[&1]),
          :limits,
          "at least one limit per key"
        )

        Enum.each(values, fn {k, n} ->
          check!(is_integer(n) and n > 0, k, "a positive integer")
        end)

        {key,
         %{
           limits: Map.new(values),
           window: %{},
           pending_requests: 0,
           pending_tokens: 0,
           active: 0,
           cooldown: nil,
           queue: :queue.new(),
           timer: nil
         }}
      end)

    clock = Keyword.get(opts, :clock, fn -> System.monotonic_time(:millisecond) end)
    max_queue = Keyword.get(opts, :max_queue, 1024)
    check!(is_function(clock, 0), :clock, "a zero-argument monotonic millisecond clock")
    check!(is_integer(max_queue) and max_queue > 0, :max_queue, "a positive integer")

    {opts[:name],
     %{
       buckets: buckets,
       leases: %{},
       clock: clock,
       vm_clock?: not Keyword.has_key?(opts, :clock),
       max_queue: max_queue
     }}
  end

  defp check!(valid, key, expected), do: Options.check!(valid, "RateLimiter", key, expected)
  defp label?(s), do: is_binary(s) and byte_size(s) in 1..256 and String.valid?(s)

  @doc false
  def reserve(name, identity, input, output, deadline) do
    if remaining(deadline) == 0,
      do: @deadline_error,
      else: call(name, {:reserve, identity, input, output, deadline}, deadline)
  end

  @doc false
  def dispatch(nil), do: :ok

  def dispatch({pid, ref, deadline, _}) do
    if remaining(deadline) == 0,
      do: @deadline_error,
      else: call(pid, {:dispatch, ref}, deadline)
  end

  # Acknowledged permits need no server round trip after the intent. The
  # shared marker orders the local dispatch against expiry even when the
  # limiter is suspended and processes the expiry before the start cast.
  @doc false
  def started(nil), do: :ok

  def started({pid, ref, deadline, marker}) do
    with false <- remaining(deadline) == 0,
         :ok <- :atomics.compare_exchange(marker, 1, @pending, @started),
         now = System.monotonic_time(:millisecond),
         true <- is_nil(deadline) or now < deadline do
      GenServer.cast(pid, {:started, ref, now})
    else
      _ -> @deadline_error
    end
  end

  @doc false
  def finish(nil, _), do: :ok

  # Always send the terminal. Abandoning its reply does not withdraw the
  # report, and the start cast and terminal arrive in sender order.
  def finish({pid, ref, deadline, _}, outcome), do: call(pid, {:finish, ref, outcome}, deadline)

  @doc false
  def release(nil), do: :ok
  def release({pid, ref, _, _}), do: GenServer.cast(pid, {:finish, ref, :unknown})

  @doc """
  Clears a configured key's provider cooldown and wakes its queue. RPM, TPM
  and concurrency reservations remain in effect. Use after the provider has
  confirmed that traffic can resume.

  `:timeout` bounds the caller's wait (5,000 ms by default). Pass
  `:infinity` or an integer in `0..4_294_967_295` milliseconds. An absent limiter
  returns `{:error, :rate_limiter_unavailable}`. Without a reply after dispatch,
  returns `{:error, :result_unconfirmed}`. The limiter may still apply the reset.
  """
  @spec reset_cooldown(atom(), key(), keyword()) ::
          :ok | {:error, :unknown_key | :rate_limiter_unavailable | :result_unconfirmed}
  def reset_cooldown(name, key, opts \\ []) do
    opts = Options.validate!(opts, "RateLimiter.reset_cooldown", timeout: CallTimeout.default())
    timeout = CallTimeout.validate!(opts[:timeout])

    case ServerCall.call(name, {:reset_cooldown, key}, timeout, :result_unconfirmed) do
      {:error, :unavailable} -> {:error, :rate_limiter_unavailable}
      reply -> reply
    end
  end

  defp call(server, message, deadline) do
    ack =
      case GenServer.whereis(server) do
        pid when is_pid(pid) and pid != self() ->
          pid |> :gen_server.send_request(message) |> receive_ack(deadline)

        _ ->
          :unavailable
      end

    case {ack, remaining(deadline)} do
      {_, 0} -> @deadline_error
      {:timeout, _} -> @deadline_error
      {{:reply, reply}, _} -> reply
      _ -> {:error, :rate_limiter_unavailable}
    end
  end

  defp receive_ack(request, nil), do: :gen_server.receive_response(request, :infinity)

  defp receive_ack(request, deadline) do
    if remaining(deadline) > @max_timer_ms do
      case :gen_server.wait_response(request, @max_timer_ms) do
        :timeout -> receive_ack(request, deadline)
        ack -> ack
      end
    else
      # receive_response removes the reply alias when the deadline expires.
      :gen_server.receive_response(request, {:abs, deadline})
    end
  end

  @impl true
  def init(state), do: {:ok, state}

  @impl true
  def handle_call({:reserve, {provider, _} = identity, input, output, deadline}, from, state) do
    key = if Map.has_key?(state.buckets, identity), do: identity, else: provider
    bucket = state.buckets[key]

    cond do
      remaining(deadline) == 0 ->
        {:reply, @deadline_error, state}

      is_nil(bucket) ->
        {:reply, {:ok, nil}, state}

      true ->
        tokens =
          if bucket.limits[:tpm],
            do: input + (output || bucket.limits[:default_output_tokens] || 4096),
            else: 0

        now = state.clock.()
        bucket = prune(bucket, now)
        wait = delay(bucket, tokens, now)

        cond do
          error = refusal(key, wait, remaining(deadline)) ->
            {:reply, error, put_in(state.buckets[key], bucket)}

          :queue.len(bucket.queue) >= state.max_queue ->
            {:reply, reject(key, :queue_full), state}

          true ->
            ref = Process.monitor(elem(from, 0))
            item = %{from: from, ref: ref, tokens: tokens, deadline: deadline}
            if wait != 0 or not :queue.is_empty(bucket.queue), do: event(:wait, key, wait)
            bucket = %{bucket | queue: :queue.in(item, bucket.queue)}
            state = put_in(state.leases[ref], {key, :waiting})
            {:noreply, drain(state, key, bucket, now)}
        end
    end
  end

  def handle_call({:finish, ref, outcome}, _, state),
    do: {:reply, :ok, finish_lease(state, ref, outcome)}

  def handle_call({:reset_cooldown, key}, _, state) do
    case Map.fetch(state.buckets, key) do
      {:ok, bucket} -> {:reply, :ok, drain(state, key, %{bucket | cooldown: nil}, state.clock.())}
      :error -> {:reply, {:error, :unknown_key}, state}
    end
  end

  def handle_call({:dispatch, ref}, _, state) do
    case state.leases[ref] do
      {key, {:reserved, lease}} ->
        if remaining(lease.deadline) == 0 do
          {:reply, @deadline_error, finish_lease(state, ref, :unused)}
        else
          state = put_in(state.leases[ref], {key, {:authorized, lease}})
          {:reply, :ok, drain(state, key, state.buckets[key], state.clock.())}
        end

      _ ->
        {:reply, {:error, :rate_limiter_unavailable}, state}
    end
  end

  @impl true
  def handle_cast({:started, ref, at}, state) do
    case state.leases[ref] do
      {key, {:authorized, lease}} -> {:noreply, start_window(state, key, ref, lease, at)}
      _ -> {:noreply, state}
    end
  end

  def handle_cast({:finish, ref, outcome}, state),
    do: {:noreply, finish_lease(state, ref, outcome)}

  defp start_window(state, key, ref, lease, at) do
    cancel_timer(lease.timer)
    now = state.clock.()
    at = if state.vm_clock?, do: at, else: now
    expiry = at + @window + Integer.mod(-at, 1000)

    bucket =
      state.buckets[key]
      |> prune(now)
      |> unreserve(lease.tokens)
      |> change_window(expiry, 1, lease.tokens)

    state = put_in(state.leases[ref], {key, {expiry, lease.tokens}})
    drain(state, key, bucket, now)
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, state),
    do: {:noreply, finish_lease(state, ref, :unknown)}

  def handle_info({:expire, ref}, state) do
    case state.leases[ref] do
      {key, {phase, lease}} when phase in [:reserved, :authorized] ->
        case remaining(lease.deadline) do
          0 ->
            if :atomics.compare_exchange(lease.marker, 1, @pending, @expired) == :ok,
              do: {:noreply, finish_lease(state, ref, :unused)},
              else: {:noreply, state}

          left ->
            lease = %{lease | timer: expiry_timer(ref, left)}
            {:noreply, put_in(state.leases[ref], {key, {phase, lease}})}
        end

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:wake, key, tag}, state) do
    bucket = state.buckets[key]

    case bucket.timer do
      {_, ^tag} -> {:noreply, drain(state, key, %{bucket | timer: nil}, state.clock.())}
      _ -> {:noreply, state}
    end
  end

  # Hosts using a manually advanced monotonic clock can wake queued callers.
  def handle_info(:tick, state) do
    now = state.clock.()

    {:noreply,
     Enum.reduce(state.buckets, state, fn {key, bucket}, acc -> drain(acc, key, bucket, now) end)}
  end

  defp finish_lease(state, ref, outcome) do
    case Map.pop(state.leases, ref) do
      {nil, _} ->
        state

      {{key, lease}, leases} ->
        Process.demonitor(ref, [:flush])
        now = state.clock.()
        bucket = prune(state.buckets[key], now)

        bucket =
          case lease do
            :waiting ->
              %{bucket | queue: :queue.filter(&(&1.ref != ref), bucket.queue)}

            {phase, lease} when phase in [:reserved, :authorized] ->
              cancel_timer(lease.timer)
              %{unreserve(bucket, lease.tokens) | active: bucket.active - 1}

            {expiry, tokens} ->
              bucket = %{bucket | active: bucket.active - 1}
              settle(bucket, key, expiry, tokens, outcome, now)
          end

        drain(%{state | leases: leases}, key, bucket, now)
    end
  end

  defp settle(bucket, key, expiry, tokens, {usage, hint}, now) do
    bucket =
      if is_integer(hint) and hint > 0 do
        event(:cooldown, key, hint)
        until = if hint > @max_timer_ms, do: :infinity, else: now + hint
        %{bucket | cooldown: max(bucket.cooldown || now, until)}
      else
        bucket
      end

    if (is_integer(usage) and bucket.limits[:tpm]) && bucket.window[expiry],
      do: change_window(bucket, expiry, 0, usage - tokens),
      else: bucket
  end

  defp settle(bucket, _, _, _, _, _), do: bucket

  defp drain(state, key, bucket, now) do
    if bucket.timer, do: Process.cancel_timer(elem(bucket.timer, 0))
    advance(state, key, %{prune(bucket, now) | timer: nil}, now)
  end

  defp advance(state, key, bucket, now) do
    case :queue.out(bucket.queue) do
      {:empty, _} ->
        put_in(state.buckets[key], bucket)

      {{:value, item}, rest} ->
        wait = delay(bucket, item.tokens, now)

        cond do
          error = refusal(key, wait, remaining(item.deadline)) ->
            GenServer.reply(item.from, error)
            Process.demonitor(item.ref, [:flush])

            advance(
              %{state | leases: Map.delete(state.leases, item.ref)},
              key,
              %{bucket | queue: rest},
              now
            )

          wait == 0 ->
            bucket = %{
              bucket
              | pending_tokens: bucket.pending_tokens + item.tokens,
                pending_requests: bucket.pending_requests + 1
            }

            lease = %{
              deadline: item.deadline,
              tokens: item.tokens,
              marker: :atomics.new(1, signed: false),
              timer: expiry_timer(item.ref, remaining(item.deadline))
            }

            state = put_in(state.leases[item.ref], {key, {:reserved, lease}})
            GenServer.reply(item.from, {:ok, {self(), item.ref, item.deadline, lease.marker}})
            advance(state, key, %{bucket | queue: rest, active: bucket.active + 1}, now)

          true ->
            # Followers can have an earlier deadline than the FIFO head.
            {queue, state, wake} = expire_followers(rest, state, key, wait)
            timeout = min(wake, remaining(item.deadline))

            timer =
              if is_integer(timeout) do
                tag = make_ref()

                {Process.send_after(
                   self(),
                   {:wake, key, tag},
                   min(max(timeout, 1), @max_timer_ms)
                 ), tag}
              end

            put_in(state.buckets[key], %{bucket | queue: :queue.in_r(item, queue), timer: timer})
        end
    end
  end

  defp expire_followers(queue, state, key, wait) do
    :queue.fold(
      fn item, {queue, state, wake} ->
        left = remaining(item.deadline)

        if left == 0 do
          GenServer.reply(item.from, refusal(key, wait, left))
          Process.demonitor(item.ref, [:flush])
          {queue, %{state | leases: Map.delete(state.leases, item.ref)}, wake}
        else
          {:queue.in(item, queue), state, min(wake, left)}
        end
      end,
      {:queue.new(), state, wait},
      queue
    )
  end

  defp remaining(nil), do: :infinity
  defp remaining(deadline), do: max(0, deadline - System.monotonic_time(:millisecond))

  defp refusal(key, wait, 0) do
    event(:reject, key, wait)
    @deadline_error
  end

  defp refusal(key, wait, left) when wait == :infinity or (is_integer(wait) and wait >= left),
    do: reject(key, wait)

  defp refusal(_, _, _), do: nil

  defp expiry_timer(_, :infinity), do: nil

  defp expiry_timer(ref, left),
    do: Process.send_after(self(), {:expire, ref}, min(left, @max_timer_ms))

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(timer), do: Process.cancel_timer(timer)

  defp reject(key, wait) do
    event(:reject, key, wait)
    {:error, {:rate_limited, key, wait}}
  end

  defp event(kind, key, wait) do
    measurements = if is_integer(wait), do: %{count: 1, wait_ms: wait}, else: %{count: 1}
    metadata = %{key: key}

    # Literal event names keep the reporter inventory checkable.
    case kind do
      :wait -> ExAgent.Telemetry.execute([:rate_limiter, :wait], measurements, metadata)
      :reject -> ExAgent.Telemetry.execute([:rate_limiter, :reject], measurements, metadata)
      :cooldown -> ExAgent.Telemetry.execute([:rate_limiter, :cooldown], measurements, metadata)
    end
  end

  defp prune(bucket, now),
    do: %{bucket | window: Map.reject(bucket.window, fn {t, _} -> t <= now end)}

  defp change_window(bucket, expiry, requests, tokens) do
    window =
      Map.update(bucket.window, expiry, {requests, tokens}, fn {r, t} ->
        {r + requests, t + tokens}
      end)

    %{bucket | window: window}
  end

  defp unreserve(bucket, tokens),
    do: %{
      bucket
      | pending_tokens: bucket.pending_tokens - tokens,
        pending_requests: bucket.pending_requests - 1
    }

  defp delay(%{cooldown: :infinity}, _, _), do: :infinity

  defp delay(bucket, estimate, now) do
    %{limits: limits, window: window} = bucket

    if estimate > (limits[:tpm] || :infinity) do
      :infinity
    else
      {_, _, wait} =
        window
        |> Enum.sort(:desc)
        |> Enum.reduce_while(
          {bucket.pending_requests + 1, bucket.pending_tokens + estimate, 0},
          fn {expiry, {r, t}}, {requests, tokens, _} ->
            if requests + r > (limits[:rpm] || :infinity) or
                 tokens + t > (limits[:tpm] || :infinity),
               do: {:halt, {requests, tokens, expiry - now}},
               else: {:cont, {requests + r, tokens + t, 0}}
          end
        )

      wait = max(wait, (bucket.cooldown || now) - now)

      pending =
        bucket.pending_requests + 1 > (limits[:rpm] || :infinity) or
          bucket.pending_tokens + estimate > (limits[:tpm] || :infinity)

      if wait == 0 and (pending or bucket.active >= (limits[:concurrency] || :infinity)),
        do: :unknown,
        else: wait
    end
  end
end
