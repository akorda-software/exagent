defmodule ExAgent.Sandbox.Docker do
  @moduledoc stability: :candidate
  @moduledoc """
  Reference Sandbox backend for a trusted local Linux Docker Engine.

  **Stability — Candidate.**

  Resolves a host-selected, locally installed Python 3 image to its image ID
  on startup. The image must provide `/usr/local/bin/python3` and declare no
  volumes. The backend uses an empty Docker CLI configuration and a Unix
  socket, with image pulls disabled. Code runs as UID/GID 65534.

  Code may write an optional PNG to `/tmp/capture.png`. The guest runner
  supervises wall time and merged stdout/stderr. Docker supplies CPU, memory,
  PID, mount and network isolation. Receipts and captures are volatile.
  """
  @behaviour ExAgent.Sandbox.Backend

  alias ExAgent.Options
  alias ExAgent.Sandbox.{Docker.Command, Local}

  @operation_label "io.exagent.sandbox.operation"
  @daemon_overhead_ms 3_000
  @cleanup_ms 2_000

  @doc """
  Start the backend with a locally installed `:image`. Set `:socket` to an
  absolute local Unix socket path (default `/var/run/docker.sock`). Accepts the
  retention and concurrency options of `ExAgent.Sandbox.Memory.start_link/1`.
  Returns `{:error, :docker_unavailable}` if the daemon, image, host executables
  or needed resource controllers cannot be verified.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    opts =
      Options.validate!(
        opts,
        "Sandbox.Docker",
        [:image, socket: "/var/run/docker.sock"] ++ Local.options(),
        [:image]
      )

    image = opts[:image]
    socket = opts[:socket]

    Options.check!(
      is_binary(image) and Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_:.\/@-]{0,511}\z/, image),
      "Sandbox.Docker",
      :image,
      "a local image reference"
    )

    Options.check!(
      is_binary(socket) and Path.type(socket) == :absolute and String.valid?(socket) and
        not String.contains?(socket, <<0>>),
      "Sandbox.Docker",
      :socket,
      "an absolute local Unix socket path"
    )

    with {:ok, command} <- Command.new(socket),
         {:ok, image_id} <- verify(command, image) do
      runner = Application.app_dir(:exagent, "priv/sandbox/runner.py")

      run = fn operation, code, policy ->
        run(command, image_id, runner, operation, code, policy)
      end

      Local.start_link(run, Keyword.drop(opts, [:image, :socket]))
    else
      _ -> {:error, :docker_unavailable}
    end
  end

  @doc false
  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}

  @impl true
  defdelegate create(server, operation, policy), to: Local
  @impl true
  defdelegate execute(server, operation, code), to: Local
  @impl true
  defdelegate read(server, operation), to: Local
  @impl true
  defdelegate capture(server, operation), to: Local
  @impl true
  defdelegate destroy(server, operation), to: Local

  defp verify(command, image) do
    Command.in_directory(fn dir ->
      info = "{{.OSType}} {{.CPUCfsQuota}} {{.MemoryLimit}} {{.SwapLimit}} {{.PidsLimit}}"
      inspect = ~s|{{.Id}} {{json (index .Config "Volumes")}}|

      with {:ok, output} <- Command.run(command, dir, ["info", "--format", info], 1_024, 5_000),
           "linux true true true true" <- String.trim(output),
           {:ok, output} <-
             Command.run(
               command,
               dir,
               ["image", "inspect", "--format", inspect, image],
               1_024,
               5_000
             ),
           [id, volumes] when volumes in ["null", "{}"] <- String.split(String.trim(output), " "),
           true <- Regex.match?(~r/\Asha256:[0-9a-f]{64}\z/, id) do
        {:ok, id}
      else
        _ -> {:error, :docker_unavailable}
      end
    end)
  end

  defp run(command, image, runner, operation, code, policy) do
    if Enum.all?(policy.mounts, &mount_source?/1) do
      Command.in_directory(fn dir ->
        program = Path.join(dir, "program.py")
        entrypoint = Path.join(dir, "runner.py")

        with :ok <- File.cp(runner, entrypoint),
             :ok <- File.chmod(entrypoint, 0o444),
             :ok <- File.write(program, code, [:exclusive, :binary]),
             :ok <- File.chmod(program, 0o444) do
          name = Path.basename(dir)
          execute(command, dir, name, image, entrypoint, program, operation, policy)
        else
          _ -> {:error, :unavailable}
        end
      end)
    else
      {:error, :invalid_mount}
    end
  end

  defp mount_source?({source, _}) do
    case File.lstat(source) do
      {:ok, %{type: type}} -> type in [:regular, :directory]
      _ -> false
    end
  end

  defp execute(command, dir, name, image, runner, program, operation, policy) do
    limits = policy.limits
    mounts = [{runner, "/exagent/runner.py"}, {program, "/exagent/program.py"} | policy.mounts]

    args = [
      "run",
      "--rm",
      "--name",
      name,
      "--label",
      "#{@operation_label}=#{operation.id}",
      "--pull",
      "never",
      "--network",
      "none",
      "--read-only",
      "--cap-drop",
      "ALL",
      "--security-opt",
      "no-new-privileges=true",
      "--user",
      "65534:65534",
      "--ipc",
      "none",
      "--ulimit",
      "core=0:0",
      "--pids-limit",
      to_string(limits.processes),
      "--memory",
      to_string(limits.memory_bytes),
      "--memory-swap",
      to_string(limits.memory_bytes),
      "--cpus",
      cpu_quota(limits.cpu_millicores),
      "--tmpfs",
      "/tmp:rw,noexec,nosuid,nodev,size=#{limits.scratch_bytes},mode=1777",
      "--workdir",
      "/tmp",
      "--env",
      "HOME=/tmp",
      "--log-driver",
      "none",
      "--no-healthcheck",
      "--entrypoint",
      "/usr/local/bin/python3"
    ]

    args =
      args ++
        Enum.flat_map(mounts, &mount_args/1) ++
        [
          image,
          "-I",
          "-B",
          "/exagent/runner.py",
          to_string(limits.time_ms),
          to_string(limits.output_bytes),
          to_string(limits.capture_bytes)
        ]

    bound = base64_size(limits.output_bytes) + base64_size(limits.capture_bytes) + 1_024

    with {:ok, bytes} <-
           Command.run(command, dir, args, bound, limits.time_ms + @daemon_overhead_ms),
         {:ok, data} <- decode(bytes, limits) do
      {:ok, data}
    else
      _ ->
        # The CLI can fail after dispatch. Confirm neither a result nor absence.
        _ = Command.run(command, dir, ["rm", "-f", "-v", name], 1_024, @cleanup_ms)
        {:unknown, :result_unconfirmed}
    end
  end

  defp cpu_quota(millicores) do
    whole = div(millicores, 1_000)
    fraction = millicores |> rem(1_000) |> Integer.to_string() |> String.pad_leading(3, "0")
    "#{whole}.#{fraction}"
  end

  defp mount_args({source, target}),
    do: [
      "--mount",
      "type=bind,source=#{source},target=#{target},readonly,bind-recursive=disabled"
    ]

  defp base64_size(bytes), do: 4 * div(bytes + 2, 3)

  defp decode(bytes, limits) do
    with {:ok,
          %{
            "status" => status,
            "exit_code" => exit_code,
            "truncated" => truncated,
            "output" => output,
            "capture" => encoded
          }} <- Jason.decode(bytes),
         {:ok, text} <- decode_bytes(output, limits.output_bytes),
         {:ok, capture} <- decode_capture(encoded, limits.capture_bytes) do
      {:ok,
       %{status: status, exit_code: exit_code, truncated: truncated, text: text, capture: capture}}
    else
      _ -> {:error, :invalid_result}
    end
  end

  defp decode_capture(nil, _), do: {:ok, nil}

  defp decode_capture(encoded, limit) do
    with {:ok, bytes} <- decode_bytes(encoded, limit), do: {:ok, {"image/png", bytes}}
  end

  defp decode_bytes(encoded, limit) when is_binary(encoded) do
    with true <- byte_size(encoded) <= base64_size(limit),
         {:ok, bytes} <- Base.decode64(encoded),
         true <- byte_size(bytes) <= limit do
      {:ok, bytes}
    else
      _ -> {:error, :invalid_result}
    end
  end

  defp decode_bytes(_, _), do: {:error, :invalid_result}
end
