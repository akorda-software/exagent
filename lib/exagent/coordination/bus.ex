defmodule ExAgent.Coordination.Bus do
  @moduledoc stability: :candidate
  @moduledoc """
  Local, host-supervised fan-out of domain signals to keyed actors and processes.

  **Stability — Candidate.**

  Start `{ExAgent.Coordination.Bus, name: MyBus}` under the host supervisor.
  Publications use one immutable snapshot of the subscriptions. Removing a
  subscription affects subsequent snapshots. Restarting the bus clears them.
  Address a running bus by its registered local atom or PID.

  The publisher reads protected ETS, matches types with
  `ExAgent.Coordination.Router`, and dispatches in input order and router
  precedence. A single finite deadline covers the batch. Each remaining
  destination gets a share of the remaining wait budget, and unused time is
  available to later destinations. Returning a receipt for every destination
  also takes local work proportional to the fan-out. For interruptible waits,
  predicates, key/input functions and activation run in a publisher-owned task
  (at most one at a time). Callbacks should be side-effect free. The actual
  PID send or `ExAgent.Coordination.Actors.dispatch/4` runs in the publisher.
  The preparation task starts under the shared `ExAgent.TaskSupervisor`; the
  deadline bounds the wait once that task has started, so a congested task
  supervisor can delay a publication beyond `:timeout`.

  With `:before_publish`, a short-lived process owned by the caller runs the
  hook over the entire batch. The caller then routes and sends the admitted
  signals itself, exactly as without a hook, so the order of sends from one
  caller is preserved. The Bus server never runs this hook. The same
  deadline covers admission and delivery.

  A dispatch to an actor waits until the actor consumes the signal. Do not
  call `publish/3` from an actor's handler: return the
  `{:publish, tag, bus, signals}` directive instead, which publishes outside
  the handler and returns the receipts as the signal `:published`.

  Each delivery identifies its signal, subscription and resolved target. The
  target is `nil` for an actor subscription whose key was not resolved before
  the deadline or whose preparation was interrupted (`{:error, :timeout}` or
  `:unconfirmed`).
  `:accepted` records a PID send or a successful actor dispatch. A key can
  explicitly return `:skip`. Expiry before delivery is `{:error, :timeout}`.
  An interrupted preparation or an uncertain activation/dispatch returns
  `:unconfirmed`; activation or an actor handler already in progress may
  finish afterwards. The bus never retries an uncertain effect.

      {:ok, _} = ExAgent.Coordination.Bus.subscribe(MyBus, "order.*", pid: self())
      {:ok, %{deliveries: _}} = ExAgent.Coordination.Bus.publish(MyBus, signal)

  See [Signals, Bus, Journal and webhooks](signals.md).
  """

  use GenServer

  alias ExAgent.{CallTimeout, Options, RuntimeTask, Telemetry}
  alias ExAgent.Coordination.{Actors, Router, Signal}
  alias ExAgent.Coordination.Actors.Lifecycle
  alias ExAgent.Coordination.Bus.Caller
  require CallTimeout

  @start_opts [:name, max_subscriptions: 1024, before_publish: nil]
  @route_opts [where: nil, priority: 0]
  @pid_opts [:pid, max_message_queue_len: 64] ++ @route_opts
  @actor_opts [:runtime, :key, :partition, activation: :if_running, signal: :signal] ++
                @route_opts
  @publish_opts [timeout: 5_000]
  @await_opts [timeout: 5_000, check: nil, where: nil]

  @type status ::
          :accepted
          | :busy
          | :hibernating
          | :unconfirmed
          | :not_running
          | :skipped
          | {:error, term()}
  @type delivery :: %{
          signal_id: String.t(),
          subscription_id: reference(),
          target: pid() | {:actor, term(), term()} | nil,
          status: status()
        }

  @doc "Starts a bus with a required local `:name` and a positive `:max_subscriptions` (1024 by default)."
  @doc validated_options: {@start_opts, [:name]}
  def start_link(opts) do
    opts = Options.validate!(opts, "Coordination.Bus", @start_opts, [:name])
    name = Options.ets_name!(Keyword.take(opts, [:name]), __MODULE__)
    limit = opts[:max_subscriptions]
    positive!(limit, :max_subscriptions)
    hook = opts[:before_publish]
    valid_mfa = match?({m, f, a} when is_atom(m) and is_atom(f) and is_list(a), hook)

    Options.check!(
      is_nil(hook) or is_function(hook, 1) or
        (valid_mfa and not List.improper?(elem(hook, 2))),
      "Coordination.Bus",
      :before_publish,
      "a unary function or {module, function, extra_arguments}"
    )

    GenServer.start_link(__MODULE__, {name, limit, hook}, name: name)
  end

  @doc "Returns a host supervisor child specification keyed by the registered name."
  def child_spec(opts),
    do: %{id: Keyword.fetch!(opts, :name), start: {__MODULE__, :start_link, [opts]}}

  @doc """
  Subscribes a local `:pid` to receive `{:signal, signal}`. Before each send,
  the publisher checks the recipient's total mailbox length against
  `:max_message_queue_len` (default 64). A full mailbox yields `:busy`.
  Concurrent senders may observe the same length, so this is a high-water
  check. PID death automatically removes the subscription.

  `:where` and `:priority` follow the router contract. Returns
  `{:ok, subscription_id}`, a router pattern error, or
  `{:error, :max_subscriptions}` when full.
  """
  @doc validated_options: {@pid_opts, [:pid]}
  def subscribe(bus, pattern, opts) do
    opts = Options.validate!(opts, "Coordination.Bus.subscribe", @pid_opts, [:pid])
    pid = opts[:pid]
    Options.check!(is_pid(pid) and node(pid) == node(), "Coordination.Bus", :pid, "a local PID")
    positive!(opts[:max_message_queue_len], :max_message_queue_len)
    register(bus, pattern, {:pid, pid, opts[:max_message_queue_len]}, opts)
  end

  @doc """
  Routes to an `Actors` runtime. `:key` receives the signal and returns
  `{:ok, id}`, `:skip` or `{:error, reason}`. `:partition` overrides the
  runtime partition. The actor receives `handle_signal(atom, signal, state)`
  with the subscription's fixed `:signal` atom (default `:signal`).

  `:activation` defaults to `:if_running`. Use
  `{:get_or_start, callback, input_fun, lifecycle_opts}` to activate via
  `Actors.get_or_start/5`. The unary input function takes the signal and
  supplies the activation input. The lifecycle options are validated when
  subscribing: a finite `:idle_timeout` requires the runtime's
  `:checkpoint_store` and raises `ArgumentError` otherwise. Attachments belong
  to the explicitly supplied client PID.
  `:where`, `:priority` and the return shape match `subscribe/3`.
  """
  @doc validated_options: {@actor_opts, [:runtime, :key]}
  def subscribe_actors(bus, pattern, opts) do
    opts =
      Options.validate!(opts, "Coordination.Bus.subscribe_actors", @actor_opts, [:runtime, :key])

    runtime = opts[:runtime]
    Options.check!(is_struct(runtime, Actors), "Coordination.Bus", :runtime, "an Actors runtime")
    Options.check!(is_function(opts[:key], 1), "Coordination.Bus", :key, "a unary function")
    Options.check!(is_atom(opts[:signal]), "Coordination.Bus", :signal, "an atom")
    validate_activation!(opts[:activation], runtime)
    runtime = Actors.partition(runtime, Keyword.get(opts, :partition, runtime.partition))
    register(bus, pattern, {:actor, runtime, opts[:key], opts[:activation], opts[:signal]}, opts)
  end

  @doc "Removes one subscription. Repeating the operation succeeds."
  def unsubscribe(bus, subscription_id), do: GenServer.call(bus, {:remove, subscription_id})

  @doc """
  Waits for the next matching publication in a fresh, monitored subscription.
  `:where` filters live signals. After registration, an optional pure
  zero-argument `:check` may return `{:ok, signal}` for a milestone already
  reached or `:pending`. The host check must select the intended milestone
  and correlation. A single finite `:timeout` covers registration, the check
  and waiting. Waiter death releases the subscription through the Bus monitor.

  Returns `{:ok, signal}`, `{:error, :timeout}`, `{:error, :not_running}`
  for an unavailable Bus, `{:error, :invalid_check_result}` when the check
  returns anything else or a signal outside `pattern`/`:where`,
  `{:error, :check_failed}` when the check or `:where` fails, or a
  subscription error (`:max_subscriptions` or a router pattern error).
  """
  @doc validated_options: {@await_opts, []}
  @spec await(atom() | pid(), String.t(), keyword()) :: {:ok, Signal.t()} | {:error, term()}
  def await(bus, pattern, opts \\ []) do
    opts = Options.validate!(opts, "Coordination.Bus.await", @await_opts)
    deadline = deadline!(opts[:timeout])
    check = opts[:check]
    where = opts[:where]

    Options.check!(
      is_nil(check) or is_function(check, 0),
      "Coordination.Bus.await",
      :check,
      "a zero-argument function"
    )

    Options.check!(
      is_nil(where) or is_function(where, 1),
      "Coordination.Bus.await",
      :where,
      "a unary function"
    )

    case Caller.run(deadline, fn -> wait_for_signal(bus, pattern, where, check, deadline) end) do
      {:error, :worker_down} -> {:error, :check_failed}
      result -> result
    end
  end

  defp wait_for_signal(bus, pattern, where, check, deadline) do
    bus = GenServer.whereis(bus) || exit({:noproc, :bus})
    monitor = Process.monitor(bus)
    target = {:pid, self(), 1}
    {predicate, failure} = await_predicate(where)

    with {:ok, _} <-
           register(
             bus,
             pattern,
             target,
             [where: predicate, priority: 0],
             CallTimeout.remaining(deadline)
           ),
         :pending <- check_milestone(check, pattern, where) do
      receive do
        {:signal, %Signal{} = signal} -> {:ok, signal}
        {:predicate_failed, ^failure} -> {:error, :check_failed}
        {:DOWN, ^monitor, :process, _, _} -> {:error, :not_running}
      after
        CallTimeout.remaining(deadline) -> {:error, :timeout}
      end
    end
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, {:noproc, _} -> {:error, :not_running}
    _, _ -> {:error, :check_failed}
  end

  defp await_predicate(nil), do: {nil, nil}

  defp await_predicate(where) do
    # A publisher evaluates the predicate in a different process. Notify the
    # waiter at most once, then let Router handle the error as for any route.
    failure = :erlang.alias([:reply])

    predicate = fn signal ->
      try do
        where.(signal)
      catch
        kind, reason ->
          send(failure, {:predicate_failed, failure})
          :erlang.raise(kind, reason, __STACKTRACE__)
      end
    end

    {predicate, failure}
  end

  defp check_milestone(nil, _, _), do: :pending

  defp check_milestone(check, pattern, where) do
    case check.() do
      :pending ->
        :pending

      {:ok, %Signal{} = signal} ->
        if Signal.valid?(signal) and Router.matches?(signal.type, pattern) and
             (is_nil(where) or where.(signal) == true),
           do: {:ok, signal},
           else: {:error, :invalid_check_result}

      _ ->
        {:error, :invalid_check_result}
    end
  catch
    _, _ -> {:error, :check_failed}
  end

  @doc """
  Publishes one signal or a list and returns `{:ok, %{deliveries: deliveries}}`.
  An empty batch or no matches produces an empty delivery list. An unavailable
  bus returns `{:error, :not_running}`. The batch `:timeout` is in milliseconds
  (default 5000). A false or failed predicate is a non-match. If a predicate
  cannot be resolved within the budget, the receipt includes that candidate.
  Each signal must be a valid envelope, as built by `Signal.new/3`; otherwise
  the call raises `ArgumentError`.

  A configured `:before_publish` receives each signal (first argument for
  an MFA). Return a valid signal or `{:ok, signal}` to route it, or
  `{:error, public_reason}` to reject the whole batch before delivery.
  The caller receives `{:error, {:rejected, reason}}`. Exceptions, exits
  and throws become `:hook_failed`, malformed returns `:invalid_hook_result`,
  and deadline expiry during admission `:timeout`. The hook runs in a
  short-lived process owned by the caller; the caller performs the sends.
  """
  @doc validated_options: {@publish_opts, []}
  @spec publish(atom() | pid(), Signal.t() | [Signal.t()], keyword()) ::
          {:ok, %{deliveries: [delivery()]}}
          | {:error, :not_running | {:rejected, term()}}
  def publish(bus, signals, opts \\ []) do
    started = System.monotonic_time()
    opts = Options.validate!(opts, "Coordination.Bus.publish", @publish_opts)
    deadline = deadline!(opts[:timeout])
    signals = if is_struct(signals, Signal), do: [signals], else: signals

    unless valid_signals?(signals) do
      raise ArgumentError, "expected a valid coordination signal or list of signals"
    end

    with {:ok, {router, hook}} <- snapshot(bus) do
      result = publish_batch(router, hook, signals, deadline)

      {deliveries, outcome} =
        case result do
          {:ok, %{deliveries: list}} -> {length(list), :published}
          {:error, {:rejected, _}} -> {0, :rejected}
        end

      Telemetry.execute(
        [:coordination, :bus, :publish],
        %{
          deliveries: deliveries,
          duration: System.monotonic_time() - started,
          signals: length(signals)
        },
        %{outcome: outcome}
      )

      result
    end
  end

  defp deadline!(timeout) do
    Options.check!(
      CallTimeout.is_finite_timeout(timeout),
      "Coordination.Bus",
      :timeout,
      "finite milliseconds"
    )

    CallTimeout.deadline(timeout)
  end

  defp publish_batch(router, nil, signals, deadline), do: fan_out(router, signals, deadline)
  defp publish_batch(_router, _hook, [], _deadline), do: {:ok, %{deliveries: []}}

  # Only admission runs in the interruptible process: no effect happens there,
  # so an expired or killed policy never delivers and the caller keeps its
  # per-destination send order.
  defp publish_batch(router, hook, signals, deadline) do
    case Caller.run(deadline, fn -> admit(signals, hook, deadline, []) end) do
      {:ok, batch} -> fan_out(router, batch, deadline)
      {:error, {:rejected, _}} = rejected -> rejected
      {:error, :timeout} -> {:error, {:rejected, :timeout}}
      {:error, :worker_down} -> {:error, {:rejected, :hook_failed}}
    end
  end

  defp admit([], _, _, acc), do: {:ok, Enum.reverse(acc)}

  defp admit([s | rest], hook, deadline, acc) do
    if CallTimeout.remaining(deadline) == 0 do
      {:error, :timeout}
    else
      with {:ok, signal} <- check_signal(hook, s), do: admit(rest, hook, deadline, [signal | acc])
    end
  end

  defp check_signal(hook, s) do
    result =
      case hook do
        {m, f, a} -> apply(m, f, [s | a])
        fun -> fun.(s)
      end

    case result do
      {:error, reason} -> {:error, {:rejected, reason}}
      {:ok, signal} -> checked(signal)
      signal -> checked(signal)
    end
  catch
    _, _ -> {:error, {:rejected, :hook_failed}}
  end

  defp checked(signal) do
    if Signal.valid?(signal), do: {:ok, signal}, else: {:error, {:rejected, :invalid_hook_result}}
  end

  defp fan_out(router, signals, deadline) do
    candidates = for s <- signals, route <- Router.route(router, s), do: {s, route}
    {:ok, %{deliveries: deliver_all(candidates, length(candidates), deadline, [])}}
  end

  defp register(bus, pattern, target, opts, timeout \\ 5_000) do
    id = make_ref()
    route_opts = [id: id, where: opts[:where], priority: opts[:priority]]

    # Validate in the caller. The outer router orders pattern candidates; a
    # guarded candidate reuses Router's predicate and error telemetry in isolation.
    with {:ok, guarded} <- Router.new([{pattern, nil, route_opts}]) do
      guard = if opts[:where], do: guarded
      route = {pattern, {target, guard}, Keyword.delete(route_opts, :where)}
      GenServer.call(bus, {:register, id, route}, timeout)
    end
  end

  @doc false
  def valid_signals?(signals) do
    is_list(signals) and not List.improper?(signals) and Enum.all?(signals, &Signal.valid?/1)
  end

  defp validate_activation!(:if_running, _runtime), do: :ok

  defp validate_activation!({:get_or_start, mod, fun, opts}, runtime)
       when is_atom(mod) and is_function(fun, 1) do
    Options.check!(
      Keyword.keyword?(opts),
      "Coordination.Bus",
      :activation,
      "lifecycle keyword options"
    )

    {config, _client} = Lifecycle.parse!(opts)
    Lifecycle.require_store!(config, configured(runtime))
  end

  defp validate_activation!(_, _runtime),
    do: Options.invalid!("Coordination.Bus", :activation, ":if_running or a get_or_start policy")

  # The running runtime's configuration decides; a runtime started later is
  # checked again on activation.
  defp configured(runtime) do
    Actors.resolve(runtime)
  rescue
    ArgumentError -> runtime
  end

  defp positive!(n, key),
    do: Options.check!(is_integer(n) and n > 0, "Coordination.Bus", key, "a positive integer")

  @impl true
  def init({name, limit, hook}) do
    table = :ets.new(name, [:set, :named_table, :protected, read_concurrency: true])
    router = Router.new!([], max_routes: limit)
    {:ok, store(%{table: table, router: router, hook: hook, monitors: %{}}, router)}
  end

  @impl true
  def handle_call({:register, id, {_, {target, _}, _} = route}, _from, state) do
    case Router.add(state.router, route) do
      {:ok, router} ->
        monitors =
          case target do
            {:pid, pid, _} ->
              Map.put(state.monitors, id, Process.monitor(pid, tag: {:subscriber, id}))

            _ ->
              state.monitors
          end

        {:reply, {:ok, id}, store(%{state | monitors: monitors}, router)}

      {:error, {:max_routes_exceeded, _}} ->
        {:reply, {:error, :max_subscriptions}, state}
    end
  end

  def handle_call({:remove, id}, _from, state) do
    if ref = state.monitors[id], do: Process.demonitor(ref, [:flush])
    {:reply, :ok, remove(state, id)}
  end

  @impl true
  def handle_info({{:subscriber, id}, ref, :process, _, _}, state) do
    if state.monitors[id] == ref, do: {:noreply, remove(state, id)}, else: {:noreply, state}
  end

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def format_status(status), do: ExAgent.Runtime.format_status(status, :redacted)

  defp remove(state, id) do
    {:ok, router} = Router.remove(state.router, id)
    store(%{state | monitors: Map.delete(state.monitors, id)}, router)
  end

  defp store(state, router) do
    true = :ets.insert(state.table, {__MODULE__, {router, state.hook}})
    %{state | router: router}
  end

  defp snapshot(pid) when is_pid(pid) and node(pid) == node() do
    with {:registered_name, name} when is_atom(name) <- Process.info(pid, :registered_name),
         table when table != :undefined <- :ets.whereis(name),
         ^pid <- :ets.info(table, :owner) do
      snapshot_table(table)
    else
      _ -> {:error, :not_running}
    end
  end

  defp snapshot(name) when is_atom(name), do: snapshot_table(name)
  defp snapshot(_), do: {:error, :not_running}

  defp snapshot_table(table) do
    {:ok, :ets.lookup_element(table, __MODULE__, 2)}
  rescue
    ArgumentError -> {:error, :not_running}
  end

  defp deliver_all([], _, _, acc), do: Enum.reverse(acc)

  defp deliver_all([{signal, route} | rest], count, deadline, acc) do
    now = System.monotonic_time(:millisecond)
    slice = min(deadline, now + max(1, div(max(0, deadline - now), count)))
    {target, guard} = route.target
    result = deliver(target, guard, signal, slice)

    acc =
      case result do
        :filtered ->
          acc

        {identity, status} ->
          outcome = if is_tuple(status), do: :error, else: status

          Telemetry.execute([:coordination, :bus, :delivery], %{count: 1}, %{
            subscription_id: route.id,
            outcome: outcome
          })

          [
            %{signal_id: signal.id, subscription_id: route.id, target: identity, status: status}
            | acc
          ]
      end

    deliver_all(rest, count - 1, deadline, acc)
  end

  defp deliver(target, guard, signal, deadline) do
    cond do
      CallTimeout.remaining(deadline) == 0 ->
        {identity(target), {:error, :timeout}}

      is_nil(guard) and elem(target, 0) == :pid ->
        send_pid(target, signal)

      true ->
        task = RuntimeTask.start(fn -> prepare(target, guard, signal, deadline) end)

        case Task.yield(task, CallTimeout.remaining(deadline)) ||
               Task.shutdown(task, :brutal_kill) do
          {:ok, {:ready, id}} -> dispatch(target, id, signal, deadline)
          {:ok, result} -> result
          _ -> {identity(target), :unconfirmed}
        end
    end
  end

  defp prepare(target, guard, signal, deadline) do
    if is_nil(guard) or Router.route(guard, signal) != [] do
      prepare_target(target, signal, deadline)
    else
      :filtered
    end
  catch
    kind, _ -> {identity(target), {:error, {:preparation_failed, kind}}}
  end

  defp prepare_target({:pid, pid, _}, _, _), do: {:ready, pid}

  defp prepare_target({:actor, runtime, key, activation, _}, signal, deadline) do
    case key.(signal) do
      {:ok, id} ->
        case activate(activation, runtime, id, signal, deadline) do
          :ok -> {:ready, id}
          error -> {{:actor, runtime.partition, id}, status(error)}
        end

      :skip ->
        {nil, :skipped}

      {:error, _} = error ->
        {nil, error}

      _ ->
        {nil, {:error, :invalid_key_result}}
    end
  end

  defp activate(:if_running, _, _, _, _), do: :ok

  defp activate({:get_or_start, callback, input, opts}, runtime, id, signal, deadline) do
    seed = input.(signal)

    if CallTimeout.remaining(deadline) > 0 do
      case Actors.get_or_start(runtime, id, callback, seed, opts) do
        {:ok, _pid} -> :ok
        {:ok, _pid, _attachment} -> :ok
        error -> error
      end
    else
      {:error, :timeout}
    end
  end

  defp dispatch({:pid, pid, _} = target, _, signal, deadline) do
    if CallTimeout.remaining(deadline) > 0,
      do: send_pid(target, signal),
      else: {pid, {:error, :timeout}}
  end

  defp dispatch({:actor, runtime, _, _, type}, id, signal, deadline) do
    timeout = CallTimeout.remaining(deadline)

    result =
      if timeout > 0 do
        Actors.dispatch_within(runtime, id, type, signal, timeout)
      else
        {:error, :timeout}
      end

    {{:actor, runtime.partition, id}, status(result)}
  rescue
    ArgumentError -> {{:actor, runtime.partition, id}, {:error, :runtime_unavailable}}
  end

  defp send_pid({:pid, pid, limit}, signal) do
    result =
      case Process.info(pid, :message_queue_len) do
        nil ->
          :not_running

        {:message_queue_len, len} when len >= limit ->
          :busy

        _ ->
          send(pid, {:signal, signal})
          :accepted
      end

    {pid, result}
  end

  defp identity({:pid, pid, _}), do: pid
  defp identity({:actor, _, _, _, _}), do: nil

  defp status(:ok), do: :accepted
  defp status({:error, :not_found}), do: :not_running

  defp status({:error, reason}) when reason in [:delivery_unconfirmed, :activation_unconfirmed],
    do: :unconfirmed

  defp status({:error, reason}) when reason in [:busy, :hibernating], do: reason
  defp status({:error, _} = error), do: error
end
