defmodule ExAgent.Mix.IgniterBootstrap do
  @moduledoc false

  @archive Igniter.Installer.TaskHelpers
  @retry "--igniter-repeat"
  @compiled "--exagent-igniter-compiled"

  def run(task, argv) do
    cond do
      @compiled in argv ->
        Mix.raise("Could not compile the ExAgent generator with Igniter")

      @retry in argv or Code.ensure_loaded?(Igniter) ->
        start_igniter!()
        compile_and_run(task, argv)

      true ->
        boot(task, argv)
    end
  end

  def args(argv) do
    if @retry in argv, do: start_igniter!()
    Enum.reject(argv, &(&1 in [@retry, @compiled]))
  end

  defp boot(task, argv) do
    # Mix can remove archive paths while loading project dependencies.
    Mix.Local.append_archives()

    if Code.ensure_loaded?(@archive) and function_exported?(@archive, :wrap_task, 3) do
      # The archive's missing-module branch adds the temporary dependency,
      # reruns the task and removes the dependency when the CLI exits.
      apply(@archive, :wrap_task, [Mix.Task.task_name(task), {__MODULE__.Pending, :run, []}, argv])
    else
      Mix.raise(
        ~s(Install the igniter_new archive or add {:igniter, "~> 0.8", only: [:dev]} and retry.)
      )
    end
  end

  defp compile_and_run(task, argv) do
    # The caller already compiled ExAgent without Igniter. Mix caches those
    # compiler tasks in this VM, so load the active variant in a new VM.
    command = [
      "do",
      "deps.compile",
      "exagent",
      "--force",
      "+",
      Mix.Task.task_name(task),
      @compiled | List.delete(argv, @retry)
    ]

    {_, status} =
      System.cmd("mix", command,
        env: [{"MIX_ENV", to_string(Mix.env())}, {"MIX_TARGET", to_string(Mix.target())}],
        into: IO.stream(:stdio, :line),
        stderr_to_stdout: true
      )

    if status != 0, do: exit({:shutdown, status})
  end

  defp start_igniter! do
    case Application.ensure_all_started(:igniter) do
      {:ok, _} -> :ok
      {:error, _} -> Mix.raise("Could not start the Igniter dependency")
    end
  end
end
