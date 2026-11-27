defmodule ExAgent.UsageLimits.Budget do
  @moduledoc stability: :stable, api_struct: :internal
  @moduledoc """
  Shared monetary admission for attempts billed to a host account.

  **Stability — Stable.**

  Attach a budget to an agent with the candidate `:spend_budget` option. Give each tenant a trusted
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

  Use `ExAgent.UsageLimits.Budget.ETS` for a local account or
  `ExAgent.UsageLimits.Budget.Postgres` for an account shared across replicas.
  """

  import ExAgent.CallTimeout, only: [is_finite_timeout: 1]
  alias ExAgent.{CallTimeout, Model, Options, Run, RuntimeTask, Telemetry}
  alias ExAgent.Message.Usage
  alias ExAgent.Models.ReqLLM
  alias ExAgent.UsageLimits.Money
  alias __MODULE__.{Adapter, Postgres}

  @label "UsageLimits.Budget"
  @new_required [:adapter, :reservation_cents]
  @new_options @new_required ++ [timeout: CallTimeout.default()]
  @max_amount 9_223_372_036_854_775_807
  @reserved 0
  @started 1
  @closed 2
  @unavailable {:error, {:accounting_unavailable, "cost", :budget_unavailable}}
  @unconfirmed {:error, :result_unconfirmed}
  @label_keys ~w(model tier agent kind)

  @enforce_keys [:adapter, :reservation_cents, :timeout]
  defstruct @enforce_keys

  @opaque t :: %__MODULE__{}

  @typedoc "Cents, with Decimal available for amounts that need exact fractional precision."
  @type cents :: number() | Decimal.t()

  @type unavailable :: {:accounting_unavailable, String.t(), :budget_unavailable}

  @typedoc "A committed snapshot of the active billing window. The window begins at a Unix millisecond."
  @type balance :: %{
          window_start: non_neg_integer(),
          limit_cents: cents(),
          charged_cents: cents() | nil,
          held_cents: cents(),
          partial?: boolean()
        }

  @typedoc "A refusal before the attempt. A finite wait is in milliseconds."
  @type admission_error ::
          {:usage_limit_exceeded, :budget_cents,
           {:retry_after_ms, pos_integer() | :infinity | :unknown}}
          | unavailable()
          | :spend_budget_policy_mismatch
          | :deadline_exceeded

  @doc validated_options: {@new_options, @new_required}
  @doc "Builds a budget with a backend, a positive reservation and a timeout (5,000 ms by default)."
  @spec new(keyword()) :: t()
  def new(opts) do
    opts = Options.validate!(opts, @label, @new_options, @new_required)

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
      Code.ensure_loaded?(module) and function_exported?(module, :reserve, 3) and
        function_exported?(module, :settle, 4)
    else
      _ -> false
    end
  end

  @doc validated_options: {[:timeout], []}
  @doc """
  Reads the active window's ceiling, confirmed charges and outstanding holds.

  Holds count across windows. They mark the balance partial until settled.
  When there is an open hold, a positive charge is a known subtotal and a
  missing subtotal is `nil`. A complete empty window reports zero. The read
  never takes the account lock or authorizes a reservation.

  Pass `timeout: milliseconds` to override the budget's default for this read.
  An adapter without the optional read returns `{:error, {:unsupported, :budget_balance}}`.
  The caller authorizes access to the budget account.
  """
  @spec balance(t(), keyword()) ::
          {:ok, balance()} | {:error, unavailable() | {:unsupported, :budget_balance}}
  def balance(%__MODULE__{adapter: {adapter, handle}} = budget, opts) do
    label = "#{@label}.balance"
    validate!(budget, label)
    opts = Options.validate!(opts, label, [:timeout])
    timeout = Keyword.get(opts, :timeout, budget.timeout)

    Options.check!(
      is_finite_timeout(timeout) and timeout > 0,
      label,
      :timeout,
      "a positive timer interval"
    )

    if function_exported?(adapter, :balance, 2) do
      invoke(CallTimeout.deadline(timeout), @unavailable, &adapter.balance(handle, &1))
    else
      {:error, {:unsupported, :budget_balance}}
    end
  end

  @doc false
  def balance_snapshot(window_start, limit, charged, held) do
    %{
      window_start: window_start,
      limit_cents: Money.from_microcents(limit),
      charged_cents: if(charged > 0 or held == 0, do: Money.from_microcents(charged)),
      held_cents: Money.from_microcents(held),
      partial?: held > 0
    }
  end

  @doc false
  def limit!(cents, label) do
    limit = Money.to_microcents(cents, :floor)

    Options.check!(
      Money.adapter_amount?(limit) and limit > 0,
      label,
      :limit_cents,
      "a positive amount in cents within the adapter's signed 64-bit range"
    )

    limit
  end

  @doc false
  def window!(window, label) do
    Options.check!(
      Money.adapter_amount?(window) and window > 0,
      label,
      :window_ms,
      "a positive signed 64-bit integer"
    )

    window
  end

  @doc """
  Closes a pending reservation with authoritative billing evidence in cents. Use zero
  when the evidence confirms that the provider did not charge. Retrying with
  the same reservation ID and billed amount returns `:ok` without a second
  charge. A different amount after closure returns
  `{:error, :budget_settlement_conflict}`. The host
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

    outcome = {:priced, amount}

    case submit(budget, id, outcome, CallTimeout.deadline(budget.timeout)) do
      :ok ->
        report_settlement(
          outcome,
          %{source: :reconciliation, reservation_id: id, labels: %{}},
          %{}
        )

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
  def reserve(config, request_id, deadline, quote_cents \\ nil, labels \\ %{})

  def reserve(nil, _request, _deadline, _quote, _labels), do: {:ok, nil}

  def reserve(
        %__MODULE__{adapter: {adapter, handle}} = config,
        request_id,
        deadline,
        quote,
        labels
      ) do
    id = Run.new_id("spend")
    amount = Money.to_microcents(quote || config.reservation_cents)
    labels = bounded_labels(labels)
    request = %{id: id, request_id: request_id, amount: amount, labels: labels}

    reply =
      invoke(
        operation_deadline(config, deadline),
        @unavailable,
        &adapter.reserve(handle, request, &1),
        config.adapter
      )

    case reply do
      :ok ->
        permit = %{
          config: config,
          id: id,
          amount: amount,
          labels: labels,
          phase: :atomics.new(1, []),
          deadline: deadline
        }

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

  @doc false
  def bounded_labels(labels) when is_map(labels) do
    for key <- @label_keys,
        value = Map.get(labels, key),
        is_binary(value) and byte_size(value) in 1..64 and String.valid?(value) and
          :binary.match(value, <<0>>) == :nomatch,
        into: %{},
        do: {key, :binary.copy(value)}
  end

  def bounded_labels(_), do: %{}

  @doc false
  def model_labels(nil, _model, _agent), do: %{}

  def model_labels(_budget, model, agent) do
    labels = %{"kind" => "model", "agent" => agent}
    Map.merge(labels, model_labels(model))
  end

  defp model_labels(model) do
    %{"model" => Model.model_name(model), "tier" => model_tier(model)}
  rescue
    _ -> %{}
  catch
    _, _ -> %{}
  end

  defp model_tier(%ReqLLM{service_tier: tier}) when is_atom(tier) and not is_nil(tier),
    do: Atom.to_string(tier)

  defp model_tier(%ReqLLM{service_tier: tier}), do: tier
  defp model_tier(_), do: nil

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
        :unknown -> report_settlement(permit, :unknown)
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
  defp settle(%{config: config, id: id, deadline: deadline} = permit, outcome) do
    case submit(config, id, outcome, operation_deadline(config, deadline)) do
      :ok ->
        report_settlement(permit, outcome)

      _ ->
        Task.Supervisor.start_child(ExAgent.TaskSupervisor, fn ->
          case submit(config, id, outcome, CallTimeout.deadline(config.timeout)) do
            :ok ->
              report_settlement(permit, outcome)

            _ ->
              Telemetry.execute(
                [:usage_limits, :budget, :settlement, :unconfirmed],
                %{count: 1},
                %{}
              )
          end
        end)
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  defp submit(%{adapter: {adapter, handle} = backend}, id, outcome, deadline) do
    invoke(deadline, @unconfirmed, &adapter.settle(handle, id, outcome, &1), backend)
  end

  defp report_settlement(permit, outcome) do
    measurements = %{reservation_cents: Money.from_microcents(permit.amount)}
    metadata = %{source: :runtime, reservation_id: permit.id, labels: permit.labels}
    report_settlement(outcome, metadata, measurements)
  end

  defp report_settlement(outcome, metadata, measurements) do
    {kind, coverage, amounts} =
      case outcome do
        {:priced, amount} ->
          {:priced, :available, %{charged_cents: Money.from_microcents(amount)}}

        {:partial, amount} ->
          {:held, :partial, %{subtotal_cents: Money.from_microcents(amount)}}

        :unused ->
          {:unused, :available, %{charged_cents: 0}}

        :unknown ->
          {:held, :unavailable, %{}}
      end

    Telemetry.execute(
      [:usage_limits, :budget, :settlement],
      Map.merge(%{count: 1}, Map.merge(measurements, amounts)),
      Map.merge(metadata, %{outcome: kind, coverage: coverage})
    )
  end

  @doc false
  def thresholds!(values, label) do
    Options.check!(
      is_list(values) and length(values) <= 100 and Enum.all?(values, &(&1 in 1..100)) and
        values == Enum.uniq(values),
      label,
      :thresholds,
      "a list of distinct whole percentages from 1 to 100"
    )

    Enum.sort(values)
  end

  @doc false
  def threshold_crossed(account, window_start, threshold, charged, limit) do
    Telemetry.execute(
      [:usage_limits, :budget, :threshold],
      %{
        count: 1,
        charged_cents: Money.from_microcents(charged),
        limit_cents: Money.from_microcents(limit)
      },
      %{account: account, window_start: window_start, threshold: threshold}
    )
  end

  @doc false
  def notify_async(notify) do
    Task.Supervisor.start_child(ExAgent.TaskSupervisor, notify)
    :ok
  catch
    :exit, _ -> :ok
  end

  @doc false
  def settlement?(:unused), do: true

  def settlement?({tag, amount}) when tag in [:priced, :partial],
    do: Money.adapter_amount?(amount)

  def settlement?(_), do: false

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

  defp invoke(deadline, failure, callback, write_backend \\ nil) do
    if CallTimeout.remaining(deadline) > 0 and not in_caller_transaction?(write_backend) do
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

  # Ecto tracks transactions in the owning process. A task would see a free
  # Repo even while its caller holds the account lock. The dynamic call keeps
  # the module compilable when Ecto (and so the PostgreSQL adapter) is absent.
  defp in_caller_transaction?({adapter, handle}) when adapter == Postgres,
    do: apply(adapter, :in_transaction?, [handle])

  defp in_caller_transaction?(_), do: false

  defp safe_call(callback, timeout, failure) do
    callback.(timeout)
  rescue
    _ -> failure
  catch
    _, _ -> failure
  end
end
