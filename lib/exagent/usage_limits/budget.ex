defmodule ExAgent.UsageLimits.Budget do
  @moduledoc stability: :candidate
  @moduledoc """
  Shared monetary admission for model attempts billed to a host account.

  **Stability — Candidate.**

  Attach a budget to an agent with `:spend_budget`. Give each tenant a trusted
  adapter handle. Descendants of the execution scope inherit its budget. Each
  physical model attempt, including Fallback attempts, reserves the configured
  amount. The first reservation is acknowledged before the logical request
  count and C7 intent. An unused reservation can be released. An attempted
  request with unknown cost keeps its hold until reconciliation.

  Amounts are integer millionths of a cent. One cent is 1,000,000 microcents.
  The reservation is a host quote. A qualified complete model price settles
  the attempt at its actual estimated cost, rounded up to a microcent. A known
  subtotal may raise the hold. Select a quote that covers the expected spend;
  the eventual price can exceed it. The budget uses the model's qualified
  prices independently of a run's per-execution cost estimator.
  """

  import ExAgent.CallTimeout, only: [is_finite_timeout: 1]
  alias ExAgent.{CallTimeout, Options, Run, RuntimeTask, Telemetry}
  alias ExAgent.Message.Usage
  alias __MODULE__.Adapter

  @label "UsageLimits.Budget"
  @microcents 1_000_000
  @max_amount 9_223_372_036_854_775_807
  @reserved 0
  @started 1
  @closed 2
  @unavailable {:error, :spend_budget_unavailable}
  @unconfirmed {:error, :result_unconfirmed}

  @enforce_keys [:adapter, :reservation_microcents, :timeout]
  defstruct @enforce_keys

  @opaque t :: %__MODULE__{}

  @typedoc "A refusal before the attempt. A finite wait is in milliseconds."
  @type admission_error ::
          {:spend_budget_exceeded, pos_integer() | :infinity | :unknown}
          | :spend_budget_unavailable
          | :deadline_exceeded

  @doc "Builds a budget with a backend, a positive reservation and a timeout (5,000 ms by default)."
  @spec new(keyword()) :: t()
  def new(opts) do
    opts =
      Options.validate!(
        opts,
        @label,
        [:adapter, :reservation_microcents, timeout: CallTimeout.default()],
        [:adapter, :reservation_microcents]
      )

    budget = struct!(__MODULE__, opts)
    validate!(budget, @label)
    budget
  end

  @doc false
  def validate!(nil, _label), do: :ok

  def validate!(
        %__MODULE__{adapter: adapter, reservation_microcents: amount, timeout: timeout} = budget,
        label
      )
      when map_size(budget) == 4 do
    Options.check!(adapter?(adapter), label, :adapter, "a {Budget.Adapter, handle} tuple")

    Options.check!(
      amount?(amount) and amount > 0,
      label,
      :reservation_microcents,
      "a positive signed 64-bit integer"
    )

    Options.check!(
      is_finite_timeout(timeout) and timeout > 0,
      label,
      :timeout,
      "a positive timer interval"
    )
  end

  def validate!(_, label), do: Options.invalid!(label, :spend_budget, "nil or a Budget")

  defp adapter?(adapter) do
    with {module, _} when is_atom(module) <- adapter do
      Code.ensure_loaded?(module) and
        Enum.all?(Adapter.behaviour_info(:callbacks), fn {name, arity} ->
          function_exported?(module, name, arity)
        end)
    else
      _ -> false
    end
  end

  @doc """
  Closes a pending reservation with authoritative billing evidence. Use zero
  when the evidence confirms that the provider did not charge. Retrying with
  the same reservation ID and billed amount returns the same receipt. A
  different amount after closure is a settlement conflict. The host
  authorizes this operation for the budget account.
  """
  @spec reconcile(t(), String.t(), non_neg_integer()) ::
          :ok | {:error, Adapter.settlement_error()}
  def reconcile(%__MODULE__{} = budget, id, billed_microcents) do
    label = "#{@label}.reconcile"
    validate!(budget, label)
    Options.check!(id?(id), label, :id, "a reservation ID")

    Options.check!(
      amount?(billed_microcents),
      label,
      :amount,
      "a non-negative signed 64-bit integer"
    )

    case submit(budget, id, {:priced, billed_microcents}, CallTimeout.deadline(budget.timeout)) do
      :ok ->
        :ok

      {:error, reason}
      when reason in [:budget_reservation_not_found, :budget_settlement_conflict] ->
        {:error, reason}

      @unavailable ->
        @unavailable

      _ ->
        @unconfirmed
    end
  end

  @doc false
  def reserve(nil, _request, _deadline), do: {:ok, nil}

  def reserve(%__MODULE__{adapter: {adapter, handle}} = config, request_id, deadline) do
    id = Run.new_id("spend")
    request = %{id: id, request_id: request_id, amount: config.reservation_microcents}

    reply =
      invoke(operation_deadline(config, deadline), @unavailable, fn timeout ->
        adapter.reserve(handle, request, timeout)
      end)

    case reply do
      :ok ->
        permit = %{config: config, id: id, phase: :atomics.new(1, []), deadline: deadline}

        if expired?(deadline) do
          release(permit)
          {:error, :deadline_exceeded}
        else
          {:ok, permit}
        end

      denial ->
        if expired?(deadline), do: {:error, :deadline_exceeded}, else: admission(denial)
    end
  end

  defp admission({:deny, delay}) when delay in [:infinity, :unknown] or delay in 1..@max_amount,
    do: {:error, {:spend_budget_exceeded, delay}}

  defp admission(_), do: @unavailable

  @doc false
  def started(nil), do: :ok

  def started(permit) do
    if :atomics.compare_exchange(permit.phase, 1, @reserved, @started) == :ok,
      do: :ok,
      else: @unavailable
  end

  @doc false
  def finish(nil, _usage, _complete?, _carried_subtotal), do: :ok

  def finish(permit, usage, complete?, carried_subtotal) do
    if :atomics.compare_exchange(permit.phase, 1, @started, @closed) == :ok do
      case terminal_price(usage, complete?, carried_subtotal) do
        :unknown -> :ok
        charge -> settle(permit, charge)
      end
    end
  end

  @doc false
  def release(nil), do: :ok

  def release(permit) do
    if :atomics.compare_exchange(permit.phase, 1, @reserved, @closed) == :ok,
      do: settle(permit, :unused)

    :ok
  end

  # The pending row is already charged. Losing a settlement receipt cannot
  # authorize another attempt. Retry the same evidence once with a fresh
  # control timeout, independent of the run's remaining lifetime.
  defp settle(%{config: config, id: id, deadline: deadline}, outcome) do
    if submit(config, id, outcome, operation_deadline(config, deadline)) != :ok do
      Task.Supervisor.start_child(ExAgent.TaskSupervisor, fn ->
        if submit(config, id, outcome, CallTimeout.deadline(config.timeout)) != :ok do
          Telemetry.execute([:spend_budget, :settlement, :unconfirmed], %{count: 1}, %{})
        end
      end)
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  defp submit(%{adapter: {adapter, handle}}, id, outcome, deadline) do
    invoke(deadline, @unconfirmed, fn timeout -> adapter.settle(handle, id, outcome, timeout) end)
  end

  @doc false
  def carry_subtotal(usage, subtotal) do
    case price(usage) do
      {_, amount} -> max(subtotal || 0, amount)
      :unknown -> subtotal
    end
  end

  defp terminal_price(usage, complete?, subtotal) do
    case price(usage) do
      {:priced, _} = price when complete? -> price
      {_, amount} -> {:partial, max(amount, subtotal || 0)}
      :unknown when is_integer(subtotal) -> {:partial, subtotal}
      :unknown -> :unknown
    end
  end

  defp price(%Usage{} = usage) do
    with :ok <- Usage.validate(usage),
         %{"subtotal_cents" => cents, "availability" => coverage}
         when coverage in ["available", "partial"] and is_number(cents) <-
           Usage.qualify(usage).accounting["cost"] do
      amount = microcents(cents)

      if coverage == "available" and amount?(amount),
        do: {:priced, amount},
        else: {:partial, min(amount, @max_amount)}
    else
      _ -> :unknown
    end
  end

  defp price(_), do: :unknown

  defp microcents(cents) when is_integer(cents), do: cents * @microcents

  defp microcents(cents) when cents <= div(@max_amount, @microcents) + 1,
    do: ceil(cents * @microcents)

  defp microcents(_), do: @max_amount + 1

  @doc false
  def amount?(value), do: value in 0..@max_amount

  @doc false
  def id?(value), do: is_binary(value) and byte_size(value) in 1..128 and String.valid?(value)

  defp operation_deadline(config, deadline),
    do: min(deadline || :infinity, CallTimeout.deadline(config.timeout))

  defp expired?(nil), do: false
  defp expired?(deadline), do: CallTimeout.remaining(deadline) == 0

  defp invoke(deadline, failure, callback) do
    if CallTimeout.remaining(deadline) > 0 do
      task =
        RuntimeTask.start(fn ->
          case CallTimeout.remaining(deadline) do
            0 -> failure
            timeout -> safe_call(callback, timeout, failure)
          end
        end)

      case Task.yield(task, CallTimeout.remaining(deadline)) do
        {:ok, reply} ->
          if expired?(deadline), do: failure, else: reply

        {:exit, _} ->
          failure

        nil ->
          Task.shutdown(task, :brutal_kill)
          failure
      end
    else
      failure
    end
  rescue
    _ -> failure
  catch
    :exit, _ -> failure
  end

  defp safe_call(callback, timeout, failure) do
    callback.(timeout)
  rescue
    _ -> failure
  catch
    _, _ -> failure
  end
end
