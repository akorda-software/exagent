"""Opt-in stdio acceptance against official third-party MCP servers, sandboxed.

No arguments prints usage. --list prints the pinned servers. Only --run downloads
(unless --servers reuses a prepared directory) and starts processes.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
# Official packages from the modelcontextprotocol organization, pinned exactly.
EVERYTHING = ("@modelcontextprotocol/server-everything", "2.2.1")
TIME = ("mcp-server-time", "2026.11.4")
BWRAP = "/usr/bin/bwrap"


def dump(path: Path, value) -> None:
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def sha(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def run(argv, log: Path, env, cwd=ROOT, timeout=600) -> None:
    with log.open("w", encoding="utf-8") as stream:
        code = subprocess.run(argv, cwd=cwd, env=env, stdout=stream, stderr=subprocess.STDOUT, timeout=timeout).returncode
    log.with_suffix(log.suffix + ".exit").write_text(f"{code}\n", encoding="utf-8")
    if code != 0:
        raise RuntimeError(f"command failed (exit {code}); inspect {log}")


def tool_env(home: Path) -> dict[str, str]:
    # Package tooling sees no provider credentials, user npm/pip config or proxies.
    home.mkdir(parents=True, exist_ok=True)
    return {
        "PATH": os.environ.get("PATH", os.defpath),
        "HOME": str(home),
        "LANG": "C.UTF-8",
        "npm_config_userconfig": str(home / "npmrc"),
        "npm_config_globalconfig": str(home / "npmrc-global"),
        "npm_config_cache": str(home / "npm-cache"),
        "npm_config_update_notifier": "false",
        "PIP_CONFIG_FILE": os.devnull,
        "PIP_DISABLE_PIP_VERSION_CHECK": "1",
        "PYTHONNOUSERSITE": "1",
    }


def prepare(servers: Path, logs: Path, interpreter: str) -> dict:
    env = tool_env(servers / "home")
    npm = shutil.which("npm") or sys.exit("npm not found")
    (servers / "npm").mkdir(parents=True)
    # No install scripts run; registry signatures and provenance attestations are verified.
    run([npm, "install", "--prefix", str(servers / "npm"), "--ignore-scripts", "--no-audit",
         "--no-fund", "--save-exact", f"{EVERYTHING[0]}@{EVERYTHING[1]}"], logs / "npm-install.log", env)
    run([npm, "audit", "signatures", "--prefix", str(servers / "npm")], logs / "npm-audit-signatures.log", env)
    venv = servers / "py" / "venv"
    run([interpreter, "-I", "-m", "venv", str(venv)], logs / "venv.log", env)
    python = venv / "bin" / "python"
    # Wheels only: no package build step executes downloaded code.
    run([str(python), "-I", "-m", "pip", "install", "--only-binary", ":all:", "--no-cache-dir",
         f"{TIME[0]}=={TIME[1]}"], logs / "pip-install.log", env)
    run([str(python), "-I", "-m", "pip", "check"], logs / "pip-check.log", env)
    freeze = subprocess.run([str(python), "-I", "-m", "pip", "freeze"], env=env, capture_output=True, text=True, check=True).stdout
    (logs / "pip-freeze.txt").write_text(freeze, encoding="utf-8")
    lock = servers / "npm" / "package-lock.json"
    manifest = {"everything": list(EVERYTHING), "time": list(TIME), "package_lock_sha256": sha(lock),
                "pip_freeze": freeze.splitlines()}
    dump(servers / "manifest.json", manifest)
    return manifest


def exposed(path: Path) -> list[str]:
    # Bind the symlink path and its target, so absolute shebangs and venv links resolve.
    real = path.resolve()
    binds = ["--ro-bind", str(real), str(real)]
    if str(real) != str(path):
        binds += ["--ro-bind", str(real), str(path)]
    return binds


def sandbox(servers: Path, runtimes: list[Path], argv: list[str]) -> list[str]:
    # Allow-list filesystem: system directories read-only, a private /tmp, no
    # home, no /run (agent or container sockets), no network, cleared environment.
    args = [BWRAP, "--unshare-all", "--die-with-parent", "--new-session", "--clearenv",
            "--proc", "/proc", "--dev", "/dev", "--tmpfs", "/tmp", "--ro-bind", "/usr", "/usr",
            "--ro-bind", "/etc", "/etc"]
    for top in ("/bin", "/sbin", "/lib", "/lib32", "/lib64"):
        if os.path.islink(top):
            args += ["--symlink", os.readlink(top), top]
        elif os.path.isdir(top):
            args += ["--ro-bind", top, top]
    args += exposed(servers)
    for runtime in runtimes:
        args += exposed(runtime)
    args += ["--setenv", "PATH", "/usr/bin:/bin", "--setenv", "HOME", "/tmp", "--setenv", "LANG", "C.UTF-8",
             "--chdir", "/tmp", "--", *argv]
    return args


def server_config(servers: Path) -> list[dict]:
    node = Path(shutil.which("node") or sys.exit("node not found")).resolve()
    venv = servers / "py" / "venv"
    cfg = dict(line.split(" = ", 1) for line in (venv / "pyvenv.cfg").read_text().splitlines() if " = " in line)
    python_home = Path(cfg["home"]).parent
    entry = servers / "npm" / "node_modules" / EVERYTHING[0] / "dist" / "index.js"
    everything = sandbox(servers, [node.parent.parent], [str(node), str(entry), "stdio"])
    time_server = sandbox(servers, [python_home], [str(venv / "bin" / TIME[0]), "--local-timezone", "Europe/Madrid"])
    return [
        {"name": "everything", "package": EVERYTHING[0], "version": EVERYTHING[1], "command": BWRAP, "args": everything[1:]},
        {"name": "time", "package": TIME[0], "version": TIME[1], "command": BWRAP, "args": time_server[1:]},
    ]


PROBE = """
import json, os, socket, sys
home, root = sys.argv[1], sys.argv[2]
seen = {p: sorted(os.listdir(p)) if os.path.isdir(p) else None for p in (home, "/run", "/tmp")}
hidden = {p: os.path.exists(p) for p in (home + "/.ssh", home + "/.config", root + "/.env", root + "/lib", "/var/run/docker.sock")}
try:
    socket.create_connection(("1.1.1.1", 443), timeout=2).close(); net = "open"
except OSError as error:
    net = f"blocked errno {error.errno}"
try:
    open("/usr/exagent-write-probe", "w"); write = "writable"
except OSError as error:
    write = f"read-only errno {error.errno}"
print(json.dumps({"listing": seen, "exists": hidden, "network": net, "usr": write, "env": sorted(os.environ)}))
"""


def sandbox_check(servers: Path) -> dict:
    # The same sandbox as the Python server: no homes, sockets, network or writes.
    venv = servers / "py" / "venv"
    cfg = dict(line.split(" = ", 1) for line in (venv / "pyvenv.cfg").read_text().splitlines() if " = " in line)
    home = str(Path.home())
    argv = sandbox(servers, [Path(cfg["home"]).parent], [str(venv / "bin" / "python"), "-I", "-c", PROBE, home, str(ROOT)])
    result = json.loads(subprocess.run(argv, capture_output=True, text=True, check=True, timeout=30).stdout)
    # Only the bound server and runtime paths exist under the home.
    assert not any(result["exists"].values()) and result["listing"]["/run"] is None, result
    assert result["listing"]["/tmp"] == [], result
    assert result["network"].startswith("blocked") and result["usr"].startswith("read-only"), result
    return result


def mix_env(run_dir: Path) -> dict[str, str]:
    env = {"PATH": os.environ.get("PATH", os.defpath), "LANG": "C.UTF-8", "EXAGENT_OFFLINE": "1",
           "MIX_ENV": "test", "HEX_OFFLINE": "1", "HOME": str(run_dir / "home")}
    for key in ("MIX_HOME", "MIX_ARCHIVES", "HEX_HOME", "REBAR_CACHE_DIR", "MIX_REBAR3", "MIX_BUILD_PATH", "MIX_DEPS_PATH"):
        if key in os.environ:
            value = Path(os.environ[key]).expanduser()
            if not value.is_absolute():
                raise ValueError(f"{key} must be an absolute tooling path")
            env[key] = str(value)
    return env


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--list", action="store_true", help="print the pinned servers and exit")
    parser.add_argument("--run", action="store_true", help="prepare (or reuse) the servers and run the probe")
    parser.add_argument("--servers", type=Path, help="reuse a directory prepared by an earlier run")
    parser.add_argument("--python", default=sys.executable, help="interpreter with venv/ensurepip for the Python server")
    parser.add_argument("--artifacts", type=Path, help="new evidence directory (default .exagent-local/checks/mcp-real-servers/<UTC>)")
    args = parser.parse_args()
    if args.list:
        print(json.dumps({"everything": EVERYTHING, "time": TIME}))
        return 0
    if not args.run:
        parser.print_usage(sys.stderr)
        return 2
    if not os.access(BWRAP, os.X_OK):
        print("bubblewrap is required at /usr/bin/bwrap", file=sys.stderr)
        return 1
    run_dir = (args.artifacts or ROOT / ".exagent-local" / "checks" / "mcp-real-servers" / time.strftime("%Y%m%dT%H%M%SZ", time.gmtime())).resolve()
    run_dir.mkdir(parents=True, exist_ok=False)
    logs = run_dir / "logs"
    logs.mkdir()
    (run_dir / "home").mkdir()
    report = {"passed": False, "servers": None}
    try:
        servers = args.servers.resolve() if args.servers else run_dir / "servers"
        report["manifest"] = json.loads((servers / "manifest.json").read_text()) if args.servers else prepare(servers, logs, args.python)
        report["sandbox"] = sandbox_check(servers)
        config = {"artifacts": str(run_dir), "servers": server_config(servers)}
        dump(run_dir / "config.json", config)
        run(["mix", "test", str((HERE / "probe.exs").relative_to(ROOT)), "--seed", "0", "--warnings-as-errors"],
            logs / "mix.log", {**mix_env(run_dir), "EXAGENT_MCP_REAL_CONFIG": str(run_dir / "config.json")})
        report["servers"] = [json.loads((run_dir / f"{s['name']}.json").read_text()) for s in config["servers"]]
        report["passed"] = True
    except BaseException as error:  # noqa: BLE001 - the report records any failure
        report["error"] = f"{type(error).__name__}: {error}"
        print(report["error"], file=sys.stderr)
    dump(run_dir / "report.json", report)
    print(run_dir / "report.json")
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    sys.exit(main())
