defmodule ExAgent.SandboxDockerTest do
  use ExUnit.Case, async: false
  @moduletag :docker

  alias ExAgent.{Sandbox, Tool}
  alias ExAgent.Sandbox.Docker
  alias ExAgent.Test.DocumentationSnippet

  setup do
    image = System.get_env("EXAGENT_SANDBOX_IMAGE", "python:3.13-alpine")
    socket = System.get_env("EXAGENT_SANDBOX_SOCKET", "/var/run/docker.sock")
    backend = start_supervised!({Docker, image: image, socket: socket})
    %{backend: backend, image: image, socket: socket}
  end

  defp sandbox(backend, opts) do
    Sandbox.new(
      Keyword.merge(
        [
          backend: {Docker, backend},
          scope: "local-docker",
          identity: %{"id" => "python", "version" => "1"}
        ],
        opts
      )
    )
  end

  defp containers(socket, id) do
    filter = "label=io.exagent.sandbox.operation=" <> id

    {names, 0} =
      System.cmd("docker", ["--host", "unix://" <> socket, "ps", "-a", "-q", "--filter", filter])

    String.split(names)
  end

  @tag :tmp_dir
  test "the documented mount check reads diagnostics with the original operation ID", %{
    backend: backend,
    tmp_dir: tmp
  } do
    input = Path.join(tmp, "dataset.txt")
    File.write!(input, "approved fixture")
    sandbox = sandbox(backend, mounts: [{input, "/inputs/dataset"}])

    snippet =
      DocumentationSnippet.block("docs/guides/tools-and-output.md", "### Check a Docker mount")

    File.chmod!(input, 0o600)
    assert {{1, text}, _} = DocumentationSnippet.eval(snippet, sandbox: sandbox)
    assert text =~ "PermissionError"

    File.chmod!(input, 0o644)
    assert {{0, ""}, _} = DocumentationSnippet.eval(snippet, sandbox: sandbox)
  end

  @tag :tmp_dir
  test "the documented Docker startup checks distinguish an absent socket and image", %{
    image: image,
    socket: socket,
    tmp_dir: tmp
  } do
    heading = "### Diagnose Docker startup"
    snippet = DocumentationSnippet.block("docs/guides/tools-and-output.md", heading, 1, "bash")

    check = fn socket_path, image_ref ->
      System.cmd("bash", ["-c", snippet.code],
        env: [{"EXAGENT_SANDBOX_SOCKET", socket_path}, {"EXAGENT_SANDBOX_IMAGE", image_ref}],
        stderr_to_stdout: true
      )
    end

    missing_socket = Path.join(tmp, "missing.sock")
    missing_image = "exagent-adoption-absent:#{System.unique_integer([:positive])}"
    controllers = "linux true true true true"

    assert {ready, 0} = check.(socket, image)
    assert ready =~ controllers
    assert ready =~ ~r/sha256:[0-9a-f]{64} (null|\{\})/
    assert {no_socket, 1} = check.(missing_socket, image)
    refute no_socket =~ controllers
    assert {no_image, status} = check.(socket, missing_image)
    assert status != 0 and no_image =~ controllers

    assert {:error, :docker_unavailable} = Docker.start_link(socket: missing_socket, image: image)
    assert {:error, :docker_unavailable} = Docker.start_link(socket: socket, image: missing_image)
  end

  @tag :tmp_dir
  test "enforces Linux isolation with cgroup quotas and read-only inputs", %{
    backend: backend,
    socket: socket,
    tmp_dir: tmp
  } do
    input = Path.join(tmp, "input.txt")
    File.write!(input, "approved-input")
    File.chmod!(input, 0o444)

    sandbox = sandbox(backend, mounts: [{input, "/inputs/data"}], limits: [cpu_millicores: 750])
    id = Sandbox.new_id()

    code = """
    import json, os, socket
    from pathlib import Path

    status = dict((line.split(":", 1)[0], line.split(":", 1)[1].strip())
                  for line in Path("/proc/self/status").read_text().splitlines())
    cgroup = Path("/sys/fs/cgroup")
    if (cgroup / "cgroup.controllers").exists():
        limits = [(cgroup / name).read_text().strip()
                  for name in ("cpu.max", "memory.max", "memory.swap.max", "pids.max")]
    else:
        limits = None

    def writable(path):
        try:
            Path(path).write_text("sandbox-write")
            return True
        except OSError:
            return False

    print(json.dumps({
        "uid": os.getuid(), "gid": os.getgid(),
        "caps": int(status["CapEff"], 16), "no_new_privs": status["NoNewPrivs"],
        "interfaces": [name for _, name in socket.if_nameindex()],
        "root_write": writable("/rootfs-test"), "mount_write": writable("/inputs/data"),
        "input": Path("/inputs/data").read_text(), "scratch_write": writable("/tmp/allowed"),
        "limits": limits,
    }))
    """

    assert {:ok, %{"operation_id" => ^id, "status" => "exited", "exit_code" => 0}} =
             Sandbox.execute(sandbox, id, code)

    assert {:ok, %{"text" => text}} = Sandbox.read(sandbox, id)

    assert %{
             "uid" => 65_534,
             "gid" => 65_534,
             "caps" => 0,
             "no_new_privs" => "1",
             "interfaces" => ["lo"],
             "input" => "approved-input",
             "root_write" => false,
             "mount_write" => false,
             "scratch_write" => true,
             "limits" => limits
           } = Jason.decode!(text)

    # Read effective cgroup settings from the real guest on cgroup v2 hosts.
    if limits do
      assert ["75000 100000", "134217728", "0", "32"] = limits
    end

    assert File.read!(input) == "approved-input"
    assert containers(socket, id) == []
  end

  test "caps merged stdout and stderr and stops producing output", %{
    backend: backend,
    socket: socket
  } do
    sandbox = sandbox(backend, limits: [output_bytes: 64])
    id = Sandbox.new_id()
    code = "import sys\nprint('stdout', flush=True)\nprint('x' * 50_000, file=sys.stderr)"

    assert {:ok, %{"status" => "output_limit", "exit_code" => nil, "truncated" => true}} =
             Sandbox.execute(sandbox, id, code)

    assert {:ok, %{"text" => "stdout\n" <> stderr}} = Sandbox.read(sandbox, id)
    assert stderr == String.duplicate("x", 57)
    assert containers(socket, id) == []
  end

  test "confirms a wall-time stop, retaining the output already written", %{
    backend: backend,
    socket: socket
  } do
    sandbox = sandbox(backend, limits: [time_ms: 350])
    id = Sandbox.new_id()
    code = "import time\nprint('started', flush=True)\ntime.sleep(90)"

    assert {:ok, %{"status" => "timed_out", "exit_code" => nil, "truncated" => false}} =
             Sandbox.execute(sandbox, id, code)

    assert {:ok, %{"text" => "started\n"}} = Sandbox.read(sandbox, id)
    assert containers(socket, id) == []
  end

  test "captures a regular PNG and declines symlinks and over-limit files", %{backend: backend} do
    sandbox = sandbox(backend, limits: [capture_bytes: 128])
    image = ExAgent.Test.Image.png_base64()
    id = Sandbox.new_id()

    code = """
    import base64, pathlib
    pathlib.Path("/tmp/capture.png").write_bytes(base64.b64decode("#{image}"))
    raise SystemExit(7)
    """

    assert {:ok, %{"status" => "exited", "exit_code" => 7}} = Sandbox.execute(sandbox, id, code)

    assert {:ok, %Tool.Content{parts: [%{"media_type" => "image/png", "data" => ^image}]}} =
             Sandbox.capture(sandbox, id)

    for code <- [
          ~s|import os; os.symlink("/exagent/program.py", "/tmp/capture.png")|,
          ~s|import pathlib; pathlib.Path("/tmp/capture.png").write_bytes(b"x" * 129)|,
          ~s|import os; os.mkfifo("/tmp/capture.png")|
        ] do
      id = Sandbox.new_id()
      assert {:ok, %{"status" => "exited", "exit_code" => 0}} = Sandbox.execute(sandbox, id, code)
      assert {:error, :capture_unavailable} = Sandbox.capture(sandbox, id)
    end
  end
end
