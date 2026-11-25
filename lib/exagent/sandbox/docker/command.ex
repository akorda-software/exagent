defmodule ExAgent.Sandbox.Docker.Command do
  @moduledoc false

  # Only this fixed script runs in the host shell. Docker args go through "$@".
  # Cap bytes before the Port mailbox, including daemon diagnostics on stderr.
  @command """
  set -o pipefail
  head=$1
  limit=$2
  shift 2
  "$@" 2>&1 | "$head" -c "$limit"
  """

  @unset ~w(BASH_ENV DOCKER_HOST DOCKER_CONTEXT DOCKER_API_VERSION DOCKER_CONFIG DOCKER_TLS_VERIFY DOCKER_TLS DOCKER_CERT_PATH DOCKER_CUSTOM_HEADERS)

  def new(socket) do
    with docker when is_binary(docker) <- System.find_executable("docker"),
         bash when is_binary(bash) <- System.find_executable("bash"),
         head when is_binary(head) <- System.find_executable("head"),
         timeout when is_binary(timeout) <- System.find_executable("timeout") do
      {:ok, %{docker: docker, bash: bash, head: head, timeout: timeout, socket: socket}}
    else
      _ -> {:error, :unavailable}
    end
  end

  def in_directory(fun) do
    name = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    dir = Path.join(System.tmp_dir!(), "exagent-sandbox-" <> name)

    case File.mkdir(dir) do
      :ok ->
        try do
          with :ok <- File.chmod(dir, 0o700) do
            fun.(dir)
          else
            _ -> {:error, :unavailable}
          end
        after
          _ = File.rm_rf(dir)
        end

      {:error, _} ->
        {:error, :unavailable}
    end
  end

  def run(command, dir, args, max_bytes, timeout) do
    # Coreutils timeout also fences the host pipeline if its Port owner dies.
    args = [
      "--kill-after=1s",
      "#{div(timeout, 1_000)}.#{fraction(timeout)}s",
      command.bash,
      "--noprofile",
      "--norc",
      "-c",
      @command,
      "exagent-sandbox",
      command.head,
      to_string(max_bytes + 1),
      command.docker,
      "--config",
      dir,
      "--host",
      "unix://" <> command.socket
      | args
    ]

    port =
      Port.open({:spawn_executable, command.timeout}, [
        :binary,
        :exit_status,
        :use_stdio,
        :stderr_to_stdout,
        :hide,
        args: args,
        env: Enum.map(@unset, &{String.to_charlist(&1), false})
      ])

    deadline = System.monotonic_time(:millisecond) + timeout + 1_250

    try do
      await(port, max_bytes, deadline, [], 0)
    after
      if Port.info(port), do: Port.close(port)
    end
  rescue
    ArgumentError -> {:error, :unavailable}
  end

  defp fraction(ms), do: ms |> rem(1_000) |> Integer.to_string() |> String.pad_leading(3, "0")

  defp await(port, limit, deadline, acc, size) do
    receive do
      {^port, {:data, chunk}} when size + byte_size(chunk) <= limit ->
        await(port, limit, deadline, [chunk | acc], size + byte_size(chunk))

      {^port, {:data, _}} ->
        {:error, :output_limit}

      {^port, {:exit_status, 0}} ->
        {:ok, IO.iodata_to_binary(Enum.reverse(acc))}

      {^port, {:exit_status, _}} ->
        {:error, :unavailable}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> {:error, :timeout}
    end
  end
end
