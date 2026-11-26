defmodule ExAgent.UsageLimits.Budget do
  @moduledoc stability: :candidate
  @moduledoc """
  Shared monetary admission for attempts billed to a host account.

  **Stability — Candidate.**

  Attach a budget to an agent with `:spend_budget`. Give each tenant a trusted
  adapter handle. Descendants of the execution scope inherit its budget. Each
  physical model attempt, including Fallback attempts, reserves the configured
  amount. Media operations and tools with a declared reservation also use
  the account. An attempted operation with unknown cost keeps its hold until
  reconciliation.

  Public amounts are in cents, with fractions allowed. The adapter stores
  integer millionths of a cent. A reservation is a host quote. A qualified
  complete price settles the attempt at its estimated cost. Both the quote
  and settlement round up to the next microcent when needed. A known
  subtotal may raise the hold. Select a quote that covers the expected spend;
  the eventual price can exceed it. The budget uses the model's qualified
  prices independently of a run's per-execution cost estimator.
  """

  import ExAgent.CallTimeout, only: [is_finite_timeout: 1]
  alias ExAgent.{CallTimeout, Options, Run, RuntimeTask, Telemetry}
  alias ExAgent.Message.Usage
  alias ExAgent.UsageLimits.Money
  alias __MODULE__.Adapter

  @label "UsageLimits.Budget"
  @max_amount 9_223_372_036_854_775_807
  @reserved 0
  @started 1
  @closed 2
  @unavailable {:error, {:accounting_unavailable, "cost", :budget_unavailable}}
  @unconfirmed {:error, :result_unconfirmed}

  @enforce_keys [:adapter, :reservation_cents, :timeout]
  defstruct @enforce_keys

  @opaque t :: %__MODULE__{}

  @typedoc "Cents, with Decimal available for amounts that need exact fractional precision."
  @type cents :: number() | Decimal.t()

  @type unavailable :: {:accounting_unavailable, String.t(), :budget_unavailable}

  @typedoc "A refusal before the attempt. A finite wait is in milliseconds."
  @type admission_error ::
          {:usage_limit_exceeded, :budget_cents,
           {:retry_after_ms, pos_integer() | :infinity | :unknown}}
          | unavailable()
          | :spend_budget_policy_mismatch
          | :deadline_exceeded

  @doc "Builds a budget with a backend, a positive reservation and a timeout (5,000 ms by default)."
  @spec new(keyword()) :: t()
  def new(opts) do
    opts =
      Options.validate!(
        opts,
        @label,
        [:adapter, :reservation_cents, timeout: CallTimeout.default()],
        [:adapter, :reservation_cents]
      )

    budget = struct!(__MODULE__, opts)
    validate!(budget, @label)
    budget
  end

  @doc false
  def validate!(nil, _label), do: :ok

  def validate!(
        %__MODULE__{adapter: adapter, reservation_cents: cents, timeout: timeout} = budget,
        label
      )
      when map_size(budget) == 4 do
    Options.check!(adapter?(adapter), label, :adapter, "a {Budget.Adapter, handle} tuple")

    Options.check!(
      Money.reservation?(cents),
      label,
      :reservation_cents,
      "a positive amount in cents within the adapter's signed 64-bit range"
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
  Closes a pending reservation with authoritative billing evidence in cents. Use zero
  when the evidence confirms that the provider did not charge. Retrying with
  the same reservation ID and billed amount returns the same receipt. A
  different amount after closure is a settlement conflict. The host
  authorizes this operation for the budget account.
  """
  @spec reconcile(t(), String.t(), cents()) ::
          :ok | {:error, Adapter.settlement_error()}
  def reconcile(%__MODULE__{} = budget, id, billed_cents) do
    label = "#{@label}.reconcile"
    validate!(budget, label)
    Options.check!(id?(id), label, :id, "a reservation ID")

    amount = Money.to_microcents(billed_cents)

    Options.check!(
      Money.adapter_amount?(amount),
      label,
      :billed_cents,
      "a non-negative amount in cents within the adapter's signed 64-bit range"
    )

    case submit(budget, id, {:priced, amount}, CallTimeout.deadline(budget.timeout)) do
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
  def reserve(config, request_id, deadline, quote_cents \\ nil)

  def reserve(nil, _request, _deadline, _quote), do: {:ok, nil}

  def reserve(%__MODULE__{adapter: {adapter, handle}} = config, request_id, deadline, quote) do
    id = Run.new_id("spend")
    amount = Money.to_microcents(quote || config.reservation_cents)
    request = %{id: id, request_id: request_id, amount: amount}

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
    do: {:error, {:usage_limit_exceeded, :budget_cents, {:retry_after_ms, delay}}}

  defp admission({:error, :spend_budget_policy_mismatch} = denial), do: denial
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
      amount = Money.to_microcents(cents)

      if coverage == "available" and Money.adapter_amount?(amount),
        do: {:priced, amount},
        else: {:partial, min(amount, @max_amount)}
    else
      _ -> :unknown
    end
  end

  defp price(_), do: :unknown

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
