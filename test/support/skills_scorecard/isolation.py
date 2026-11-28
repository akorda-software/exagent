"""Local tooling and the filesystem boundary for blind consumers."""

from contextlib import contextmanager
import getpass
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


CC_ALTERNATIVE = "/etc/alternatives/cc"
TOOLING = (
    "PATH", "HOME", "LANG", "LC_ALL", "MIX_HOME", "MIX_ARCHIVES", "MIX_REBAR3",
    "HEX_HOME", "HEX_CACERTS_PATH", "REBAR_CACHE_DIR",
)


def mix_env(*, editor="codex", fetch=False, database=None):
    env = {key: os.environ[key] for key in TOOLING if key in os.environ}
    env.update(
        MIX_ENV="test", MIX_TARGET="host", ERL_FLAGS="+S 2:2", EXAGENT_OFFLINE="1",
        EXAGENT_SKILLS_EDITOR=editor, HEX_OFFLINE="0" if fetch else "1",
        PGUSER=getpass.getuser(),
    )
    if database:
        socket, port = database
        env.update(EXAGENT_SCORECARD_SOCKET=str(socket), PGPORT=str(port))
    return env


def tool_roots(env):
    roots = []
    for executable in ("erl", "elixir"):
        path = shutil.which(executable, path=env["PATH"])
        if not path:
            raise ValueError(f"Missing {executable} on PATH")
        root = Path(path).resolve().parent.parent
        if not root.is_relative_to("/usr"):
            roots.append(root)
    for key in ("MIX_HOME", "MIX_ARCHIVES", "MIX_REBAR3", "HEX_HOME"):
        if key not in env:
            continue
        path = Path(env[key]).resolve(strict=True)
        path = path if path.is_dir() else path.parent
        roots = [root for root in roots if not root.is_relative_to(path)]
        if not any(path.is_relative_to(root) for root in roots):
            roots.append(path)
    return roots


def mounts(app, env, database):
    roots = tool_roots(env)
    # Keep only the direct runtimes and system commands on the shell's PATH.
    runtime_bins = [str(Path(shutil.which(name, path=env["PATH"])).resolve().parent)
                    for name in ("erl", "elixir")]
    env["PATH"] = os.pathsep.join([*dict.fromkeys(runtime_bins), "/usr/bin", "/bin"])
    env["REBAR_CACHE_DIR"] = "/tmp/rebar"
    for key in ("MIX_HOME", "MIX_ARCHIVES", "MIX_REBAR3", "HEX_HOME"):
        if key in env:
            env[key] = str(Path(env[key]).resolve(strict=True))
    env["TMPDIR"] = "/tmp"
    # A distro cc link can leave /usr. Preserve that link so GCC finds its helpers.
    system = [
        "/usr", "/bin", "/lib", "/lib64", "/etc/passwd", "/etc/group",
        "/etc/nsswitch.conf", "/etc/resolv.conf", "/etc/hosts", "/etc/ld.so.cache",
        "/etc/ssl/certs", "/etc/localtime", CC_ALTERNATIVE,
    ]
    entries = [(str(path), str(path), False) for path in [*map(Path, system), *roots] if path.exists()]
    if database:
        socket, _ = database
        entries.append((str(socket), str(socket), False))
    return [*entries, (str(app), str(app), True)]


def sandbox(app, env, *, database=None):
    """Bind the app at its original path to preserve Mix manifests."""
    cmd = [
        "bwrap", "--die-with-parent", "--unshare-pid", "--unshare-ipc",
        "--unshare-uts", "--unshare-net", "--proc", "/proc", "--dev", "/dev", "--tmpfs", "/tmp",
    ]
    for source, target, writable in mounts(app, env, database):
        if target == CC_ALTERNATIVE and Path(source).is_symlink():
            cmd.extend(["--symlink", os.readlink(source), target])
            continue
        cmd.extend(["--bind" if writable else "--ro-bind", source, target])
    cmd += ["--chdir", str(app), "--"]
    if "HEX_HOME" in env:
        cached_hex = env["HEX_HOME"]
        env["HEX_HOME"] = "/tmp/hex"
        cmd += ["/bin/sh", "-ec",
                'mkdir "$HEX_HOME"; cp "$1/cache.ets" "$HEX_HOME"; '
                'ln -s "$1/packages" "$HEX_HOME/packages"; shift; exec "$@"',
                "scorecard-mix", cached_hex]
    return cmd


def codex_namespace(app, env, database, executable, auth, root):
    """Give Codex a clean home with only its subscription authentication."""
    entries = mounts(app, env, database)
    entries += [(str(executable.parent), "/opt/codex", False), (str(auth), str(auth), False)]
    for name in ("null", "zero", "full", "random", "urandom", "tty"):
        path = f"/dev/{name}"
        entries.append((path, path, True))
    cached_hex = env.get("HEX_HOME")
    if cached_hex:
        env["HEX_HOME"] = "/tmp/hex"
    return [
        "unshare", "--user", "--map-root-user", "--mount", "--pid", "--fork", "--kill-child",
        sys.executable, str(Path(__file__).resolve()), str(root), str(app), json.dumps(entries),
        cached_hex or "", f"/opt/codex/{executable.name}",
    ]


def enter_codex_namespace(root, app, entries, cached_hex, command):
    root = Path(root)
    run = lambda *argv: subprocess.run(argv, check=True)
    run("mount", "-t", "tmpfs", "-o", "mode=0755", "tmpfs", root)
    for name in ("dev", "tmp", "proc"):
        (root / name).mkdir()
    run("mount", "-t", "proc", "proc", root / "proc")
    for source, target, writable in entries:
        original = Path(source)
        destination = root / target.lstrip("/")
        destination.parent.mkdir(parents=True, exist_ok=True)
        if original.is_symlink() and target in ("/bin", "/lib", "/lib64", CC_ALTERNATIVE):
            destination.symlink_to(os.readlink(original))
            continue
        if original.is_dir():
            destination.mkdir(exist_ok=True)
        else:
            destination.touch()
        run("mount", "--bind", original.resolve(), destination)
        if not writable:
            run("mount", "-o", "remount,bind,ro", destination)
    if cached_hex:
        cached = Path(cached_hex)
        writable = root / "tmp/hex"
        writable.mkdir()
        shutil.copyfile(cached / "cache.ets", writable / "cache.ets")
        (writable / "packages").symlink_to(cached / "packages")
    (root / "old-root").mkdir()
    os.chdir(root)
    run("pivot_root", ".", "old-root")
    os.chdir("/")
    run("umount", "-l", "/old-root")
    Path("/old-root").rmdir()
    os.chdir(app)
    os.execv(command[0], command)


@contextmanager
def postgres(work, pg_bin, port, log):
    """Each client sees a single fresh cluster through a private Unix socket."""
    with tempfile.TemporaryDirectory(prefix="pg-", dir=work) as temporary, log.open("wb") as output:
        root = Path(temporary)
        socket, data = root / "s", root / "data"
        socket.mkdir()
        if len(os.fsencode(socket / f".s.PGSQL.{port}")) > 107:
            raise ValueError("The PostgreSQL socket path is too long. Use a shorter work path.")
        env = {key: os.environ[key] for key in ("PATH", "LANG", "LC_ALL") if key in os.environ}

        def pg(binary, *args):
            subprocess.run(
                [pg_bin / binary, *args], env=env, cwd=root, check=True,
                stdout=output, stderr=subprocess.STDOUT, timeout=60,
            )

        pg("initdb", "-D", data, "--auth=trust", "--no-locale", "--encoding=UTF8")
        try:
            pg("pg_ctl", "-D", data, "-l", root / "server.log", "-w", "-o",
               f"-p {port} -c listen_addresses='' -c unix_socket_directories='{socket}'", "start")
            yield socket, port
        finally:
            if (data / "postmaster.pid").exists():
                pg("pg_ctl", "-D", data, "-m", "fast", "-w", "stop")
            server_log = root / "server.log"
            if server_log.is_file():
                output.write(server_log.read_bytes())


if __name__ == "__main__":
    _, root, app, entries, cached_hex, *command = sys.argv
    enter_codex_namespace(root, app, json.loads(entries), cached_hex, command)
