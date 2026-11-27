defmodule ExAgent.Mix.MachineOutput do
  @moduledoc false

  def run(fun) do
    device = Process.group_leader()
    stderr = Process.whereis(:standard_error)

    with_stderr_console(fn ->
      Process.group_leader(self(), stderr)

      try do
        fun.(device)
      after
        Process.group_leader(self(), device)
        Logger.flush()
      end
    end)
  end

  def with_stderr_console(run) do
    handlers =
      for %{module: :logger_std_h, config: %{type: :standard_io}} = handler <-
            :logger.get_handler_config(),
          do: handler

    stderr_console(handlers, run)
  end

  defp stderr_console([], run), do: run.()

  defp stderr_console([%{id: id, module: module, config: config} = handler | rest], run) do
    :ok = :logger.remove_handler(id)

    try do
      :ok =
        :logger.add_handler(id, module, %{handler | config: %{config | type: :standard_error}})

      stderr_console(rest, run)
    after
      Logger.flush()
      _ = :logger.remove_handler(id)
      :ok = :logger.add_handler(id, module, handler)
    end
  end
end
