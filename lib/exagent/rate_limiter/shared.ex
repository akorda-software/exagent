defmodule ExAgent.RateLimiter.Shared do
  @moduledoc false

  import ExAgent.CallTimeout, only: [is_finite_timeout: 1]

  alias ExAgent.{Options, Run, RuntimeTask}
  alias ExAgent.Message.Usage

  defstruct [:adapter, :handle, :timeout, :request, :deadline, :phase]

  @fresh 0
  @authorizing 1
  @authorized 2
  @started 3
  @settled 4
  @expired {:error, :deadline_exceeded}
  @unavailable {:error, :rate_limiter_unavailable}
  @unconfirmed {:error, :result_unconfirmed}
  @migration_required {:error, {:rate_limiter_migration_required, 1}}
  @retry_initial_ms 25
  @retry_max_ms 1_000

  def config!(nil), do: nil

  def config!(opts) do
    label = "RateLimiter shared"

    opts =
      Options.validate!(opts, label, [:adapter, lease_ms: 120_000, timeout: 5_000], [:adapter])

    Options.check!(adapter?(opts[:adapter]), label, :adapter, "an {Adapter, handle} tuple")

    for key <- [:lease_ms, :timeout] do
      ms = opts[key]
      Options.check!(is_finite_timeout(ms) and ms > 0, label, key, "a positive timer interval")
    end

    {adapter, handle} = opts[:adapter]
    %{adapter: adapter, handle: handle, lease_ms: opts[:lease_ms], timeout: opts[:timeout]}
  end

  defp adapter?({module, _}) when is_atom(module) do
    Code.ensure_loaded?(module) and
      Enum.all?(ExAgent.RateLimiter.Adapter.behaviour_info(:callbacks), fn {fun, arity} ->
        function_exported?(module, fun, arity)
      end)
  end

  defp adapter?(_), do: false

  def permit(config, key, limits, tokens, deadline) do
    phase = :atomics.new(1, [])

    %__MODULE__{
      adapter: config.adapter,
      handle: config.handle,
      timeout: config.timeout,
      request: %{
        id: Run.new_id("quota_attempt"),
        key: key,
        limits: Map.take(limits, [:rpm, :tpm, :concurrency]),
        estimated_tokens: tokens
      },
      deadline: min(deadline || :infinity, now() + config.lease_ms),
      phase: phase
    }
  end

  def authorize(permit) do
    with :ok <- check_deadline(permit),
         :ok <- transition(permit, @fresh, @authorizing) do
      reply =
        invoke(operation_deadline(permit), @unavailable, fn timeout ->
          # Use the remaining lifetime, not a timestamp from this VM. The DB
          # expiry begins when it accepts the reservation, after this sample.
          case remaining(permit.deadline) do
            0 ->
              @expired

            ttl ->
              permit.adapter.acquire(
                permit.handle,
                Map.put(permit.request, :ttl_ms, ttl),
                timeout
              )
          end
        end)

      case reply do
        :ok ->
          with :ok <- transition(permit, @authorizing, @authorized), do: check_deadline(permit)

        _ ->
          with :ok <- check_deadline(permit), do: admission_receipt(reply)
      end
    end
  end

  defp admission_receipt({:deny, wait}) when (is_integer(wait) and wait > 0) or wait == :infinity,
    do: {:deny, wait}

  defp admission_receipt(@expired), do: @expired
  defp admission_receipt(@migration_required), do: @migration_required
  defp admission_receipt(_), do: @unavailable

  def started(permit) do
    with :ok <- check_deadline(permit),
         :ok <- transition(permit, @authorized, @started),
         do: check_deadline(permit)
  end

  def finish(permit, {tokens, hint}, usage) do
    if transition(permit, @started, @settled) == :ok do
      outcome = {:attempted, qualified_total(tokens, usage), hint}

      reply =
        invoke(operation_deadline(permit), @unconfirmed, fn timeout ->
          settle(permit, outcome, timeout)
        end)

      case check_deadline(permit) do
        :ok when reply == :ok ->
          :ok

        :ok ->
          settle_later(permit, outcome, :retry)
          @unavailable

        @expired ->
          if reply != :ok, do: settle_later(permit, outcome, :late_retry)
          @expired
      end
    else
      :ok
    end
  end

  def release(permit) do
    case :atomics.exchange(permit.phase, 1, @settled) do
      @authorized -> settle_later(permit, :unused)
      @started -> settle_later(permit, {:attempted, :unknown, nil})
      _ -> :ok
    end
  end

  def reset(config, key, deadline) do
    case invoke(min(deadline, now() + config.timeout), @unconfirmed, fn timeout ->
           config.adapter.reset_cooldown(config.handle, key, timeout)
         end) do
      :ok -> :ok
      @unavailable -> @unavailable
      @migration_required -> @migration_required
      _ -> @unconfirmed
    end
  end

  defp check_deadline(permit), do: if(remaining(permit.deadline) > 0, do: :ok, else: @expired)

  defp transition(permit, from, to) do
    if :atomics.compare_exchange(permit.phase, 1, from, to) == :ok, do: :ok, else: @unavailable
  end

  defp qualified_total(tokens, %Usage{} = usage) when is_integer(tokens) do
    case Usage.qualify(usage).accounting["quality"] do
      "reported" -> {:reported, tokens}
      "normalized" -> {:normalized, tokens}
      "mixed" -> {:mixed, tokens}
      _ -> :unknown
    end
  end

  defp qualified_total(_, _), do: :unknown

  defp settle(permit, outcome, timeout) do
    permit.adapter.settle(permit.handle, permit.request.key, permit.request.id, outcome, timeout)
  end

  # Only the owner of the terminal phase starts a background report. Every
  # retry uses the same attempt ID and outcome, including after a lost ACK.
  defp settle_later(permit, outcome, mode \\ :release) do
    _ =
      Task.Supervisor.start_child(ExAgent.TaskSupervisor, fn ->
        case mode do
          :retry ->
            retry_until_deadline(permit, outcome, @retry_initial_ms)

          :late_retry ->
            retry_settlement(permit, outcome, now() + permit.timeout, 0)

          :release ->
            invoke(now() + permit.timeout, @unconfirmed, &settle(permit, outcome, &1))
        end
      end)

    :ok
  catch
    :exit, _ -> :ok
  end

  defp retry_until_deadline(permit, outcome, delay) do
    if remaining(permit.deadline) > delay do
      Process.sleep(delay)

      if retry_settlement(permit, outcome, operation_deadline(permit), delay) != :ok do
        retry_until_deadline(permit, outcome, min(delay * 2, @retry_max_ms))
      end
    end
  end

  defp retry_settlement(permit, outcome, deadline, delay) do
    invoke(deadline, @unconfirmed, fn _timeout ->
      ExAgent.Telemetry.execute(
        [:rate_limiter, :settlement_retry],
        %{count: 1, delay_ms: delay},
        %{key: permit.request.key}
      )

      adapter_call(remaining(deadline), @unconfirmed, &settle(permit, outcome, &1))
    end)
  end

  defp operation_deadline(permit), do: min(permit.deadline, now() + permit.timeout)

  defp invoke(deadline, failure, callback) do
    if remaining(deadline) > 0 do
      task = RuntimeTask.start(fn -> adapter_call(remaining(deadline), failure, callback) end)

      case Task.yield(task, remaining(deadline)) do
        {:ok, reply} ->
          if remaining(deadline) > 0, do: reply, else: failure

        nil ->
          Task.shutdown(task, :brutal_kill)
          failure

        {:exit, _} ->
          failure
      end
    else
      failure
    end
  catch
    :exit, _ -> failure
  end

  defp adapter_call(0, failure, _), do: failure

  defp adapter_call(timeout, failure, callback) do
    callback.(timeout)
  rescue
    _ -> failure
  catch
    _, _ -> failure
  end

  defp remaining(deadline), do: max(0, deadline - now())
  defp now, do: System.monotonic_time(:millisecond)
end
