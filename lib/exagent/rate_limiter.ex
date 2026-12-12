defmodule ExAgent.RateLimiter do
  @moduledoc stability: :stable
  @moduledoc """
  Supervised provider quota admission shared by agent definitions.

  **Stability — Stable.**

      {ExAgent.RateLimiter,
       name: MyApp.ModelQuota,
       limits: %{"google" => [rpm: 60, tpm: 100_000, concurrency: 4]}}

  Set `:rate_limiter` on the agent to the same local name or its PID. Use an
  atom or a `{:via, Registry, {registry, tenant}}` name to follow replacements.
  Keys are provider strings or `{provider, model}` string pairs. A provider
  uses one granularity. Unconfigured keys pass through. Each configured limit is a
  positive integer. A TPM estimate uses the request projection and output cap, or the
  configured `:default_output_tokens` estimate (4096) when no cap is set.

  The default limiter coordinates a FIFO queue on this node. The one-minute
  window rounds expiry up to the next second. The queue holds at most
  `:max_queue` waiters per key (default 1024).
  Fallback's `:fallback_on_quota_denial` policy requests immediate admission.
  It leaves queued callers in order and returns a refusal if capacity is busy.
  A zero-argument `:clock` can supply monotonic milliseconds for quota time.
  Reservation, authorization and settlement replies share the run deadline
  on the VM monotonic clock. An unused permit expires at that deadline.
  The limiter still applies a dispatched attempt's settlement if it receives
  the report late. Missing terminal usage leaves the estimate charged.

  To share quota across replicas, configure `shared: [adapter: {module, handle}]`. Each
  replica keeps a local registered name and uses the same backend scope and
  limits. See `ExAgent.RateLimiter.Adapter` and `ExAgent.RateLimiter.Postgres`.
  Shared admission returns quota refusals immediately. `:lease_ms` (120,000)
  caps each attempt and `:timeout` (5,000) caps backend calls. Both are nested
  under `:shared`. Use `:clock` and `:max_queue` in local mode.
  """
  use GenServer
  alias ExAgent.{CallTimeout, Options, ServerCall}
  alias ExAgent.RateLimiter.Shared

  @type key :: String.t() | {String.t(), String.t()}
  @type name :: atom() | {:via, module(), term()}
  @type server :: name() | pid()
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
  def server?(pid) when is_pid(pid), do: node(pid) == node()
  def server?(name), do: name?(name)

  defp name?({:via, Registry, {registry, _}}), do: local_atom?(registry)
  defp name?({:via, Registry, {registry, _, _}}), do: local_atom?(registry)
  defp name?({:via, Registry, _}), do: false
  defp name?({:via, module, _}), do: local_atom?(module)
  defp name?(name), do: local_atom?(name)

  defp local_atom?(term), do: is_atom(term) and term not in [nil, false, true, :undefined]

  defp config!(opts) do
    opts =
      Options.validate!(opts, "RateLimiter", [:name, :limits, :clock, :max_queue, :shared], [
        :name,
        :limits
      ])

    check!(name?(opts[:name]), :name, "a local registered atom or via name")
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
           queue: :gb_trees.empty(),
           next_ticket: 0,
           timer: nil
         }}
      end)

    shared = Shared.config!(opts[:shared])

    check!(
      is_nil(shared) or not Enum.any?([:clock, :max_queue], &Keyword.has_key?(opts, &1)),
      :shared,
      "options without :clock or :max_queue"
    )

    clock = Keyword.get(opts, :clock, fn -> System.monotonic_time(:millisecond) end)
    max_queue = Keyword.get(opts, :max_queue, 1024)
    check!(is_function(clock, 0), :clock, "a zero-argument monotonic millisecond clock")
    check!(is_integer(max_queue) and max_queue > 0, :max_queue, "a positive integer")

    {opts[:name],
     %{
       buckets: buckets,
       leases: %{},
       deadlines: :gb_trees.empty(),
       deadline_timer: nil,
       shared: shared,
       clock: clock,
       vm_clock?: not Keyword.has_key?(opts, :clock),
       max_queue: max_queue
     }}
  end

  defp check!(valid, key, expected), do: Options.check!(valid, "RateLimiter", key, expected)
  defp label?(s), do: is_binary(s) and byte_size(s) in 1..256 and String.valid?(s)

  @doc false
  def reserve(name, identity, input, output, deadline, mode \\ :wait) do
    if remaining(deadline) == 0,
      do: @deadline_error,
      else: reserve_before_deadline(name, identity, input, output, deadline, mode)
  end

  defp reserve_before_deadline(name, identity, input, output, deadline, mode) do
    case call(name, {:reserve, identity, input, output, deadline, mode}, deadline) do
      {:shared, shared, key, limits, tokens} ->
        {:ok, Shared.permit(shared, key, limits, tokens, deadline)}

      reply ->
        reply
    end
  end

  @doc false
  def dispatch(nil), do: :ok

  def dispatch(%Shared{request: %{key: key}} = permit) do
    case Shared.authorize(permit) do
      {:deny, wait} -> reject(key, wait)
      reply -> reply
    end
  end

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
  def started(%Shared{} = permit), do: Shared.started(permit)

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
  def finish(permit, outcome, usage \\ nil)
  def finish(nil, _, _), do: :ok

  def finish(%Shared{request: %{key: key}} = permit, {_, hint} = outcome, usage) do
    reply = Shared.finish(permit, outcome, usage)
    if reply == :ok and is_integer(hint) and hint > 0, do: event(:cooldown, key, hint)
    reply
  end

  # Always send the terminal. Abandoning its reply does not withdraw the
  # report, and the start cast and terminal arrive in sender order.
  def finish({pid, ref, deadline, _}, outcome, _),
    do: call(pid, {:finish, ref, outcome}, deadline)

  @doc false
  def release(nil), do: :ok
  def release(%Shared{} = permit), do: Shared.release(permit)
  def release({pid, ref, _, _}), do: GenServer.cast(pid, {:finish, ref, :unknown})

  @doc false
  def attempt_deadline(%Shared{deadline: deadline}, _), do: deadline
  def attempt_deadline(_, deadline), do: deadline

  @doc """
  Clears a configured key's provider cooldown and wakes its queue. RPM, TPM
  and concurrency reservations remain in effect. Use after the provider has
  confirmed that traffic can resume.

  `:timeout` bounds the caller's wait (5,000 ms by default). Pass
  `:infinity` or an integer in `0..4_294_967_295` milliseconds. An absent limiter
  returns `{:error, :rate_limiter_unavailable}`. Without a reply after dispatch,
  returns `{:error, :result_unconfirmed}`. The limiter may still apply the reset.
  A confirmed missing PostgreSQL quota schema returns
  `{:error, {:rate_limiter_migration_required, 1}}`.
  With a shared adapter, the reset applies across replicas and also uses the
  configured backend timeout.
  """
  @spec reset_cooldown(server(), key(), keyword()) ::
          :ok
          | {:error,
             :unknown_key
             | :rate_limiter_unavailable
             | :result_unconfirmed
             | ExAgent.RateLimiter.Adapter.migration_required()}
  def reset_cooldown(name, key, opts \\ []) do
    opts = Options.validate!(opts, "RateLimiter.reset_cooldown", timeout: CallTimeout.default())
    timeout = CallTimeout.validate!(opts[:timeout])
    deadline = if timeout == :infinity, do: :infinity, else: now() + timeout

    case ServerCall.call(name, {:reset_cooldown, key}, timeout, :result_unconfirmed) do
      {:error, :unavailable} -> {:error, :rate_limiter_unavailable}
      {:shared, shared} -> Shared.reset(shared, key, deadline)
      reply -> reply
    end
  end

  defp call(server, message, deadline) do
    ack =
      case local_pid(server, deadline) do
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

  defp local_pid(server, deadline) do
    case ServerCall.whereis(server, deadline || :infinity) do
      pid when is_pid(pid) and node(pid) == node() -> pid
      _ -> nil
    end
  rescue
    error in ArgumentError ->
      if match?({:via, Registry, _}, server), do: nil, else: reraise(error, __STACKTRACE__)
  catch
    :exit, _ -> nil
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

  @impl GenServer
  def format_status(status), do: ExAgent.Runtime.format_status(status, :redacted)

  @impl true
  def init(state), do: {:ok, state}

  @impl true
  def handle_call(
        {:reserve, {provider, _} = identity, input, output, deadline, mode},
        from,
        state
      ) do
    key = if Map.has_key?(state.buckets, identity), do: identity, else: provider
    bucket = state.buckets[key]

    cond do
      remaining(deadline) == 0 ->
        {:reply, @deadline_error, state}

      is_nil(bucket) ->
        {:reply, {:ok, nil}, state}

      is_nil(input) and Map.has_key?(bucket.limits, :tpm) ->
        {:reply, {:error, :token_estimate_required}, state}

      state.shared ->
        tokens = estimate_tokens(bucket.limits, input, output)
        {:reply, {:shared, state.shared, key, bucket.limits, tokens}, state}

      true ->
        tokens = estimate_tokens(bucket.limits, input, output)

        now = state.clock.()
        bucket = prune(bucket, now)
        wait = delay(bucket, tokens, now)
        queue_empty? = :gb_trees.is_empty(bucket.queue)

        cond do
          error = refusal(key, wait, remaining(deadline)) ->
            {:reply, error, put_in(state.buckets[key], bucket)}

          :gb_trees.size(bucket.queue) >= state.max_queue ->
            {:reply, reject(key, :queue_full), state}

          mode == :immediate and (wait != 0 or not queue_empty?) ->
            refusal_wait = if wait == 0, do: :unknown, else: wait
            {:reply, reject(key, refusal_wait), put_in(state.buckets[key], bucket)}

          true ->
            ref = Process.monitor(elem(from, 0))
            item = %{from: from, ref: ref, tokens: tokens, deadline: deadline}
            state = track_deadline(state, deadline, ref)

            if wait == 0 and queue_empty? do
              {state, bucket} = grant(state, key, bucket, item)
              {:noreply, put_in(state.buckets[key], bucket)}
            else
              event(:wait, key, wait)
              ticket = bucket.next_ticket

              bucket = %{
                bucket
                | queue: :gb_trees.insert(ticket, item, bucket.queue),
                  next_ticket: ticket + 1
              }

              state = put_in(state.leases[ref], {key, {:waiting, ticket, deadline}})
              {:noreply, drain(state, key, bucket, now)}
            end
        end
    end
  end

  def handle_call({:finish, ref, outcome}, _, state),
    do: {:reply, :ok, finish_lease(state, ref, outcome)}

  def handle_call({:reset_cooldown, key}, _, %{shared: shared} = state) when not is_nil(shared) do
    reply =
      if Map.has_key?(state.buckets, key), do: {:shared, shared}, else: {:error, :unknown_key}

    {:reply, reply, state}
  end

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
    state = forget_deadline(state, lease.deadline, ref)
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
  # DOWN consumed this monitor's only notification. Flushing here scans the
  # rest of the mailbox for a notification that has already arrived.
  def handle_info({:DOWN, ref, :process, _, _}, state),
    do: {:noreply, finish_lease(state, ref, :unknown, false)}

  def handle_info({:timeout, timer, :expire}, %{deadline_timer: {_, timer}} = state) do
    state =
      %{state | deadline_timer: nil}
      |> expire_due(System.monotonic_time(:millisecond))
      |> schedule_next_expiry()

    {:noreply, state}
  end

  def handle_info({:timeout, _, :expire}, state), do: {:noreply, state}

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

  defp finish_lease(state, ref, outcome, demonitor? \\ true) do
    case Map.pop(state.leases, ref) do
      {nil, _} ->
        state

      {{key, lease}, leases} ->
        if demonitor?, do: Process.demonitor(ref, [:flush])
        now = state.clock.()
        bucket = prune(state.buckets[key], now)
        state = %{state | leases: leases}

        {state, bucket} =
          case lease do
            {:waiting, ticket, deadline} ->
              {forget_deadline(state, deadline, ref),
               %{bucket | queue: :gb_trees.delete(ticket, bucket.queue)}}

            {phase, lease} when phase in [:reserved, :authorized] ->
              {forget_deadline(state, lease.deadline, ref),
               %{unreserve(bucket, lease.tokens) | active: bucket.active - 1}}

            {expiry, tokens} ->
              bucket = %{bucket | active: bucket.active - 1}
              {state, settle(bucket, key, expiry, tokens, outcome, now)}
          end

        drain(state, key, bucket, now)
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
    if :gb_trees.is_empty(bucket.queue) do
      put_in(state.buckets[key], bucket)
    else
      {ticket, item} = :gb_trees.smallest(bucket.queue)
      wait = delay(bucket, item.tokens, now)

      cond do
        error = refusal(key, wait, remaining(item.deadline)) ->
          GenServer.reply(item.from, error)
          Process.demonitor(item.ref, [:flush])
          state = %{state | leases: Map.delete(state.leases, item.ref)}
          state = forget_deadline(state, item.deadline, item.ref)
          advance(state, key, %{bucket | queue: :gb_trees.delete(ticket, bucket.queue)}, now)

        wait == 0 ->
          bucket = %{bucket | queue: :gb_trees.delete(ticket, bucket.queue)}
          {state, bucket} = grant(state, key, bucket, item)
          advance(state, key, bucket, now)

        true ->
          timer =
            if is_integer(wait) do
              tag = make_ref()
              {Process.send_after(self(), {:wake, key, tag}, min(wait, @max_timer_ms)), tag}
            end

          put_in(state.buckets[key], %{bucket | timer: timer})
      end
    end
  end

  defp grant(state, key, bucket, item) do
    marker = :atomics.new(1, signed: false)
    lease = %{deadline: item.deadline, tokens: item.tokens, marker: marker}
    state = %{state | leases: Map.put(state.leases, item.ref, {key, {:reserved, lease}})}
    GenServer.reply(item.from, {:ok, {self(), item.ref, item.deadline, marker}})

    {state,
     %{
       bucket
       | pending_tokens: bucket.pending_tokens + item.tokens,
         pending_requests: bucket.pending_requests + 1,
         active: bucket.active + 1
     }}
  end

  # Waiting and granted permits share the same VM deadline index. Keeping
  # tickets in a separate FIFO index lets a follower expire independently.
  defp track_deadline(state, nil, _ref), do: state

  defp track_deadline(state, deadline, ref) do
    deadlines =
      case :gb_trees.lookup(deadline, state.deadlines) do
        :none -> :gb_trees.insert(deadline, MapSet.new([ref]), state.deadlines)
        {:value, refs} -> :gb_trees.update(deadline, MapSet.put(refs, ref), state.deadlines)
      end

    state = %{state | deadlines: deadlines}

    case state.deadline_timer do
      {next, _} when next <= deadline -> state
      _ -> schedule_expiry(state, deadline)
    end
  end

  defp forget_deadline(state, nil, _ref), do: state

  defp forget_deadline(state, deadline, ref) do
    case :gb_trees.lookup(deadline, state.deadlines) do
      :none ->
        state

      {:value, refs} ->
        refs = MapSet.delete(refs, ref)

        if MapSet.size(refs) == 0 do
          state = %{state | deadlines: :gb_trees.delete(deadline, state.deadlines)}

          case state.deadline_timer do
            {^deadline, _} -> schedule_next_expiry(state)
            _ -> state
          end
        else
          %{state | deadlines: :gb_trees.update(deadline, refs, state.deadlines)}
        end
    end
  end

  defp first_deadline(deadlines) do
    unless :gb_trees.is_empty(deadlines), do: :gb_trees.smallest(deadlines)
  end

  defp schedule_next_expiry(state) do
    case first_deadline(state.deadlines) do
      nil -> schedule_expiry(state, nil)
      {deadline, _} -> schedule_expiry(state, deadline)
    end
  end

  defp schedule_expiry(state, deadline) do
    if state.deadline_timer, do: Process.cancel_timer(elem(state.deadline_timer, 1))

    timer =
      if deadline do
        delay = min(remaining(deadline), @max_timer_ms)
        {deadline, :erlang.start_timer(delay, self(), :expire)}
      end

    %{state | deadline_timer: timer}
  end

  defp expire_due(state, now) do
    case first_deadline(state.deadlines) do
      {deadline, refs} when deadline <= now ->
        state = %{state | deadlines: :gb_trees.delete(deadline, state.deadlines)}
        refs |> Enum.reduce(state, &expire_lease(&2, &1)) |> expire_due(now)

      _ ->
        state
    end
  end

  defp expire_lease(state, ref) do
    case state.leases[ref] do
      {key, {:waiting, ticket, _}} ->
        now = state.clock.()
        bucket = prune(state.buckets[key], now)
        item = :gb_trees.get(ticket, bucket.queue)
        {_, head} = :gb_trees.smallest(bucket.queue)
        GenServer.reply(item.from, refusal(key, delay(bucket, head.tokens, now), 0))
        finish_lease(state, ref, :unused)

      {_, {phase, lease}} when phase in [:reserved, :authorized] ->
        if :atomics.compare_exchange(lease.marker, 1, @pending, @expired) == :ok,
          do: finish_lease(state, ref, :unused),
          else: state

      _ ->
        state
    end
  end

  defp remaining(nil), do: :infinity
  defp remaining(deadline), do: max(0, deadline - now())
  defp now, do: System.monotonic_time(:millisecond)

  defp estimate_tokens(%{tpm: _} = limits, input, output),
    do: input + (output || limits[:default_output_tokens] || 4096)

  defp estimate_tokens(_, _, _), do: 0

  defp refusal(key, wait, 0) do
    event(:reject, key, wait)
    @deadline_error
  end

  defp refusal(key, wait, left) when wait == :infinity or (is_integer(wait) and wait >= left),
    do: reject(key, wait)

  defp refusal(_, _, _), do: nil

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
