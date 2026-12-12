defmodule ExAgent.Tool.Composition do
  @moduledoc false
  alias ExAgent.{CallTimeout, Options, RuntimeTask, Tool}
  alias ExAgent.Tool.{Execution, Receipt}

  def many(entries, opts) do
    opts = Execution.options!(opts, max_concurrency: 4, failure_policy: :collect)
    concurrency = opts[:max_concurrency]
    Options.check!(concurrency in 1..32, "Tool.execute_many", :max_concurrency, "1 to 32")

    Options.check!(
      opts[:failure_policy] in [:collect, :fail_fast],
      "Tool.execute_many",
      :failure_policy,
      ":collect or :fail_fast"
    )

    entries = entries!(entries, opts, :batch, 64)

    results =
      if opts[:failure_policy] == :collect do
        wave(entries, opts)
      else
        entries
        |> Enum.chunk_every(concurrency)
        |> Enum.reduce_while([], fn entries, previous ->
          results = wave(entries, opts)
          next = results ++ previous

          if Enum.all?(results, fn {_, receipt, _} -> success?(receipt) end),
            do: {:cont, next},
            else: {:halt, next}
        end)
      end

    finish(entries, results, opts)
  end

  defp wave(entries, opts) do
    owner = self()

    Task.Supervisor.async_stream_nolink(
      ExAgent.TaskSupervisor,
      entries,
      fn {i, agent, args, _} ->
        ExAgent.RuntimeTask.with_owner(owner, fn ->
          {:ok, receipt} = Execution.run(agent, args, opts)
          {i, receipt, System.unique_integer([:monotonic])}
        end)
      end,
      ordered: true,
      max_concurrency: opts[:max_concurrency],
      timeout: :infinity,
      zip_input_on_exit: true
    )
    |> Enum.map(fn
      {:ok, result} ->
        result

      {:exit, {{i, _, _, _}, _reason}} ->
        {i, %Receipt{status: :unknown, reason: :worker_exit}, nil}
    end)
  end

  def chain(steps, input, opts) do
    opts = Execution.options!(opts)
    entries = entries!(steps, opts, :chain, 32)

    results =
      Enum.reduce_while(entries, [], fn {i, agent, fun, _}, acc ->
        prior = Enum.reverse(acc) |> Enum.map(&elem(&1, 1))
        receipt = mapped_run(agent, fun, [input, prior], opts)
        next = [{i, receipt, i} | acc]
        if success?(receipt), do: {:cont, next}, else: {:halt, next}
      end)

    finish(entries, results, opts)
  end

  defp entries!(entries, opts, mode, limit) when is_list(entries) and length(entries) <= limit do
    Enum.with_index(entries, fn entry, i ->
      {tool, args, undo_opts} =
        case entry do
          {tool, args} -> {tool, args, []}
          {tool, args, options} -> {tool, args, options}
          _ -> raise ArgumentError, "expected {tool, arguments} or {tool, arguments, options}"
        end

      if mode == :batch and match?(%Tool{concurrency: :exclusive}, tool),
        do: raise(ArgumentError, "exclusive tools cannot run in parallel batches")

      if mode == :chain and not is_function(args, 2),
        do: raise(ArgumentError, "expected a two-argument step mapper")

      undo =
        case Options.validate!(undo_opts, "Tool entry", [:compensate]) do
          [] ->
            nil

          [compensate: {undo, mapper}] when is_function(mapper, 1) ->
            {Execution.agent!(undo, Keyword.delete(opts, :attempts)), mapper}

          _ ->
            raise ArgumentError, "expected compensate: {tool, one_argument_mapper}"
        end

      {i, Execution.agent!(tool, opts), args, undo}
    end)
  end

  defp entries!(_, _, _, limit),
    do: raise(ArgumentError, "expected a list of at most #{limit} tool entries")

  defp mapped_run(agent, mapper, params, opts) do
    deadline = opts[:deadline] || :infinity

    with :ok <- time_left(deadline),
         {:ok, args} <- mapped_args(mapper, params, deadline),
         :ok <- time_left(deadline) do
      {:ok, receipt} = Execution.run(agent, args, opts)
      receipt
    else
      {:error, reason} -> %Receipt{status: :not_executed, reason: reason}
    end
  end

  defp time_left(deadline) do
    if CallTimeout.remaining(deadline) == 0, do: {:error, :deadline_exceeded}, else: :ok
  end

  defp mapped_args(mapper, params, deadline) do
    case RuntimeTask.run_until(deadline, fn -> map_args(mapper, params, deadline) end) do
      {:ok, result} -> result
      {:exit, _} -> {:error, :argument_mapping_failed}
      :timeout -> {:error, :deadline_exceeded}
    end
  end

  defp map_args(mapper, params, deadline) do
    with :ok <- time_left(deadline), do: {:ok, apply(mapper, params)}
  catch
    _, _ -> {:error, :argument_mapping_failed}
  end

  defp finish(entries, results, opts) do
    by_index = Map.new(results, fn {i, receipt, _} -> {i, receipt} end)
    receipts = Enum.map(entries, fn {i, _, _, _} -> Map.get(by_index, i, skipped()) end)

    groups =
      Enum.group_by(Enum.with_index(receipts), fn {r, _} -> group(r.status) end, &elem(&1, 1))

    report =
      Map.merge(
        %{
          confirmed: [],
          failed: [],
          unknown: [],
          not_started: [],
          receipts: receipts,
          compensations: []
        },
        groups
      )

    if Enum.all?(receipts, &success?/1) do
      {:ok, report}
    else
      compensations =
        for {i, %Receipt{status: :succeeded} = receipt, _} <-
              Enum.sort_by(results, &elem(&1, 2), :desc),
            {_, _, _, {undo, mapper}} <- [Enum.at(entries, i)] do
          {i, mapped_run(undo, mapper, [receipt], Keyword.delete(opts, :attempts))}
        end

      {:error, %{report | compensations: compensations}}
    end
  end

  defp group(:succeeded), do: :confirmed
  defp group(:unknown), do: :unknown
  defp group(:not_executed), do: :not_started
  defp group(_), do: :failed
  defp skipped, do: %Receipt{status: :not_executed, reason: :not_started}

  defp success?(receipt), do: receipt.status == :succeeded and is_nil(receipt.reason)
end
