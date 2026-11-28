# EXAGENT_OFFLINE=1 MIX_ENV=test python3 examples/cancellable_batch.py --output /tmp/batch.json [--stall]

defmodule CancellableBatch do
  alias ExAgent.{Message, Models.Test, RunError}
  alias ExAgent.Message.Part

  def run(args) do
    {opts, []} =
      OptionParser.parse!(args, strict: [output: :string, timeout: :integer, stall: :boolean])

    path = opts[:output] || Mix.raise("Pass --output PATH.")
    timeout = Keyword.get(opts, :timeout, 30_000)
    if timeout <= 0, do: Mix.raise("Pass a positive --timeout in milliseconds.")

    owner = self()
    cancel = make_ref()
    deadline = now() + timeout

    {:ok, _handler} =
      System.trap_signal(:sigusr2, fn ->
        send(owner, {:cancel, cancel})
        :ok
      end)

    {:ok, supervisor} = Task.Supervisor.start_link()

    task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        collect(deadline, timeout, opts[:stall])
      end)

    outcome =
      with {:ok, rows} <- await(task, cancel, deadline) do
        publish(path, rows, cancel, deadline)
      end

    # Keep the signal handler installed until this standalone command exits.
    System.halt(exit_code(outcome))
  end

  defp collect(deadline, timeout, stall?) do
    Enum.reduce_while(["first", "second"], {:ok, []}, fn id, {:ok, rows} ->
      model = model(id, timeout, stall?)
      stream = ExAgent.run_stream(ExAgent.new(model: model), id, deadline: deadline)

      case Enum.reduce(stream, nil, &terminal/2) do
        {:ok, output} ->
          IO.puts("#{id} accepted")
          {:cont, {:ok, [%{id: id, output: output} | rows]}}

        error ->
          {:halt, error}
      end
    end)
  end

  defp terminal({:result, %{status: :succeeded, output: output}}, _), do: {:ok, output}
  defp terminal({:result, %{status: status}}, _), do: {:error, status}
  defp terminal({:error, %RunError{reason: reason}}, _), do: {:error, reason}
  defp terminal(_event, previous), do: previous

  defp await(task, cancel, deadline) do
    ref = task.ref

    receive do
      {:cancel, ^cancel} ->
        Task.shutdown(task, :brutal_kill)
        {:error, :cancelled}

      {^ref, result} ->
        Process.demonitor(ref, [:flush])
        result

      {:DOWN, ^ref, :process, _pid, _reason} ->
        {:error, :batch_worker_died}
    after
      max(deadline - now(), 0) ->
        Task.shutdown(task, :brutal_kill)
        {:error, :deadline_exceeded}
    end
  end

  defp publish(path, reversed_rows, cancel, deadline) do
    data = Jason.encode_to_iodata!(Enum.reverse(reversed_rows))
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
    staged = Path.join(Path.dirname(path), ".#{Path.basename(path)}.#{suffix}.tmp")

    with {:ok, file} <- File.open(staged, [:write, :binary, :exclusive]) do
      try do
        written =
          try do
            IO.binwrite(file, [data, "\n"])
          after
            File.close(file)
          end

        with :ok <- written,
             :ok <- check_control(cancel, deadline),
             do: File.rename(staged, path)
      after
        File.rm(staged)
      end
    end
  end

  defp check_control(cancel, deadline) do
    receive do
      {:cancel, ^cancel} -> {:error, :cancelled}
    after
      0 -> if now() < deadline, do: :ok, else: {:error, :deadline_exceeded}
    end
  end

  defp model("second", timeout, true) do
    waiting = fn ->
      IO.puts("second waiting for model")
      Process.sleep(timeout)
    end

    reply = Message.new_response([%Part.Text{content: "Second answer."}], finish_reason: :stop)
    %Test{script: [Test.stream([await: waiting], {:finish, reply})]}
  end

  defp model(id, _timeout, _stall?), do: %Test{label: "Answer for #{id}."}

  defp now, do: System.monotonic_time(:millisecond)

  defp exit_code(:ok) do
    IO.puts("Batch published.")
    0
  end

  defp exit_code({:error, :cancelled}) do
    IO.puts(:stderr, "Batch cancelled.")
    130
  end

  defp exit_code({:error, :deadline_exceeded}) do
    IO.puts(:stderr, "Batch timed out.")
    124
  end

  defp exit_code(_error) do
    IO.puts(:stderr, "Batch failed.")
    1
  end
end

CancellableBatch.run(System.argv())
