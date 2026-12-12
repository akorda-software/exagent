"""Prepare a generated Phoenix consumer and run the offline three-node soak."""

import argparse
from datetime import datetime, timezone
import hashlib
import os
from pathlib import Path
import shutil
import signal
import subprocess
import tempfile

from report import report


ROOT = Path(__file__).resolve().parents[3]
SUPPORT = Path(__file__).resolve().parent


def utc():
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def postgres_bin(explicit):
    if explicit:
        candidates = [explicit]
    else:
        candidates = []
        for command in ("pg_config", "pg_ctl"):
            if path := shutil.which(command):
                if command == "pg_ctl":
                    candidates.append(Path(path).parent)
                else:
                    probe = subprocess.run([path, "--bindir"], capture_output=True, text=True, timeout=5)
                    if probe.returncode == 0:
                        candidates.append(Path(probe.stdout.strip()))
    for directory in candidates:
        if all((directory / name).is_file() for name in ("initdb", "pg_ctl")):
            return directory.resolve()
    raise RuntimeError("Pass --pg-bin or set EXAGENT_SOAK_PG_BIN to the native PostgreSQL bin directory.")


def isolated_env(work, pg_port):
    mix_home = Path(os.environ.get("MIX_HOME", Path.home() / ".mix"))
    archives = Path(os.environ.get("MIX_ARCHIVES", mix_home / "archives"))
    hex_home = Path(os.environ.get("HEX_HOME", Path.home() / ".hex"))
    shutil.copytree(archives, work / "mix/archives")
    shutil.copytree(hex_home / "packages/hexpm", work / "hex/packages/hexpm")
    shutil.copyfile(hex_home / "cache.ets", work / "hex/cache.ets")
    env = {
        "PATH": os.environ["PATH"],
        "HOME": os.environ["HOME"],
        "LANG": "C.UTF-8",
        "MIX_HOME": str(work / "mix"),
        "MIX_ARCHIVES": str(work / "mix/archives"),
        "HEX_HOME": str(work / "hex"),
        "HEX_OFFLINE": "1",
        "REBAR_CACHE_DIR": str(work / "rebar"),
        "REBAR_GLOBAL_CONFIG_DIR": str(work / "rebar-config"),
        "ERL_FLAGS": "+S 4:4 +SDcpu 2 +SDio 2",
        "MIX_ENV": "test",
        "EXAGENT_OFFLINE": "1",
        "EXAGENT_FRAMEWORK_CORE": str(work / "core"),
        "PGUSER": "postgres",
        "PGPORT": str(pg_port),
    }
    rebar = os.environ.get("MIX_REBAR3")
    if not rebar:
        rebar = subprocess.check_output(
            ["elixir", "-e", "IO.write(Mix.Rebar.local_rebar_path(:rebar3))"],
            env={**env, "MIX_HOME": str(mix_home)}, text=True, timeout=15,
        ).strip()
    shutil.copy2(shutil.which(rebar) or rebar, work / "mix/rebar3")
    env["MIX_REBAR3"] = str(work / "mix/rebar3")
    return env


def copy_inputs(work, evidence):
    core, host, support = (work / name for name in ("core", "consumer", "soak"))
    core.mkdir()
    for name in ("lib", "priv", "docs", "mix.exs", "README.md"):
        source = ROOT / name
        if source.is_dir():
            shutil.copytree(source, core / name)
        else:
            shutil.copyfile(source, core / name)
    for source in (ROOT / "test/fixtures/phx_skeleton").rglob("*.source"):
        path = host / source.relative_to(ROOT / "test/fixtures/phx_skeleton").with_suffix("")
        path.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, path)
    shutil.copytree(SUPPORT, support, ignore=shutil.ignore_patterns("__pycache__"))
    with (evidence / "sources.sha256").open("w") as manifest:
        for directory in (core, host, support):
            for file in sorted(path for path in directory.rglob("*") if path.is_file()):
                print(hashlib.sha256(file.read_bytes()).hexdigest(), file.relative_to(work), file=manifest)


def configure_host(work):
    host = work / "consumer"
    application = host / "lib/chat_host/application.ex"
    source = application.read_text()
    anchor = "name: ChatHost.Agents.Conversations,"
    if source.count(anchor) != 1:
        raise RuntimeError("Cannot find the generated Conversations child.")
    source = source.replace(anchor, anchor + " registry: :global, idle_timeout: 20_000,")
    # The controller owns the scripted model receipts. Let it reconcile
    # them before a generated chat's default policy can cancel the run.
    recovery = "actor: :system,"
    if source.count(recovery) != 1:
        raise RuntimeError("Cannot find the generated chat recovery child.")
    application.write_text(source.replace(
        recovery, recovery + " policy: ExAgent.Continuation.Recovery.Policy.default(model: :leave),"
    ))
    worker = host / "lib/chat_host/agents/billing/refunds/worker.ex"
    source = worker.read_text()
    start, end = "  defp record_receipt(key, reference) do", "  defp dump_model("
    if source.count(start) != 1 or source.count(end) != 1:
        raise RuntimeError("Cannot find the generated job's receipt adapter.")
    before, _, remaining = source.partition(start)
    _, _, after = remaining.partition(end)
    before = before.replace("  import Ecto.Query\n", "").replace("  alias ChatHost.Repo, as: Repo\n", "")
    before = before.replace('  @receipts "exagent_background_receipts"\n', "")
    before = before.replace("&record_receipt/2", "&Soak.Effect.write/2").replace(
        "&lookup_receipt/1", "&Soak.Effect.lookup/1"
    )
    model = "Background.agent(reconcile: &Soak.Effect.lookup/1)"
    if before.count(model) != 1:
        raise RuntimeError("Cannot find the generated job's scripted model.")
    before = before.replace(model, model + " |> Soak.Model.track()")
    worker.write_text(before + end + after)
    shutil.copyfile(work / "soak/host.exs", host / "lib/soak_host.ex")


def execute(label, argv, cwd, env, evidence, timeout):
    log = evidence / f"{label}.log"
    with log.open("wb") as output:
        result = subprocess.run(argv, cwd=cwd, env=env, stdout=output,
                                stderr=subprocess.STDOUT, timeout=timeout)
    print(f"{label}: {result.returncode} ({log})", flush=True)
    if result.returncode:
        raise RuntimeError(f"{label} exited {result.returncode}. See {log}.")


def soak(args, work, evidence, seconds):
    pg = postgres_bin(args.pg_bin)
    copy_inputs(work, evidence)
    env = isolated_env(work, args.pg_port)
    host, data, socket = (work / name for name in ("consumer", "postgres", "pg"))
    socket.mkdir(mode=0o700)
    if len(os.fsencode(socket / f".s.PGSQL.{args.pg_port}")) >= 104:
        raise RuntimeError(f"PostgreSQL socket path is too long: {socket}")
    cli = [
        ("deps", ["deps.get", "--check-locked"], 300),
        ("install-chat", ["exagent.install", "--chat", "--auth", "--yes"], 600),
        ("generate-job", ["exagent.gen.agent", "Billing.Refunds", "--durable", "--yes"], 300),
        ("generate-approvals", ["exagent.gen.approvals", "--yes"], 300),
    ]
    for label, argv, timeout in cli:
        execute(label, ["mix", *argv], host, env, evidence, timeout)
    configure_host(work)
    execute("compile", ["mix", "compile", "--warnings-as-errors"], host, env, evidence, 600)
    execute("postgres-init", [pg / "initdb", "-D", data, "--username=postgres",
                              "--auth-local=trust", "--auth-host=reject", "--no-locale",
                              "--encoding=UTF8"],
            work, env, evidence, 60)
    with (data / "postgresql.conf").open("a") as conf:
        socket_setting = str(socket).replace("'", "''")
        print("\nlisten_addresses = ''", f"port = {args.pg_port}",
              f"unix_socket_directories = '{socket_setting}'", "unix_socket_permissions = 0700",
              "timezone = 'UTC'", "statement_timeout = '5s'", sep="\n", file=conf)
    pg_ctl = [pg / "pg_ctl", "-D", data, "-w", "-t", "20"]
    try:
        execute("postgres-start", [*pg_ctl, "-l", evidence / "postgres.log", "start"],
                work, env, evidence, 30)
        for task in ("ecto.create", "ecto.migrate"):
            execute(task, ["mix", task], host, env, evidence, 120)
        execute("workload", ["mix", "run", "--no-start", work / "soak/runner.exs",
                             str(args.seed), str(seconds), evidence, pg / "pg_ctl", data],
                host, env, evidence, seconds + 300)
    finally:
        if (data / "postmaster.pid").exists():
            execute("postgres-stop", [*pg_ctl, "-m", "fast", "stop"], work, env, evidence, 30)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    duration = parser.add_mutually_exclusive_group()
    duration.add_argument("--short", action="store_true", help="run the 20-minute gate (default)")
    duration.add_argument("--hours", type=int, choices=range(1, 25), metavar="1–24")
    duration.add_argument("--minutes", type=int, metavar="MINUTES", help="use a shorter diagnostic duration")
    parser.add_argument("--seed", type=int, default=41008)
    parser.add_argument("--pg-port", type=int, default=int(os.environ.get("EXAGENT_SOAK_PG_PORT", "55804")))
    parser.add_argument("--pg-bin", type=Path, default=os.environ.get("EXAGENT_SOAK_PG_BIN") or None)
    parser.add_argument("--artifacts", type=Path, default=ROOT / ".exagent-local/soak",
                        help="parent directory for dated reports")
    args = parser.parse_args()
    seconds = args.hours * 3600 if args.hours else (args.minutes if args.minutes is not None else 20) * 60
    if not 0 < seconds <= 86_400 or not 0 < args.pg_port < 65_536 or args.seed < 0:
        parser.error("Use a positive duration up to 24 hours, a valid port and a nonnegative seed.")
    started = utc()
    evidence = (args.artifacts / f"{started.replace(':', '').replace('-', '')}-seed{args.seed}-{os.getpid()}").resolve()
    evidence.mkdir(mode=0o700, parents=True)
    print(f"Soak seed {args.seed}, {seconds}s. Evidence: {evidence}", flush=True)
    error = None
    try:
        with tempfile.TemporaryDirectory(prefix="exagent-soak.", dir="/var/tmp") as work:
            soak(args, Path(work), evidence, seconds)
    except (OSError, RuntimeError, KeyboardInterrupt, subprocess.SubprocessError) as exc:
        error = str(exc) or type(exc).__name__
        print(error, flush=True)
    finally:
        metadata = {"seed": args.seed, "seconds": seconds, "started_at": started,
                    "finished_at": utc(), "pg_port": args.pg_port, "execution_error": error}
        result = report(evidence, metadata)
        verdict = "Passed" if result["passed"] else "Failed"
        print(f"{verdict}. Summary: {evidence / 'summary.json'}", flush=True)
        for failure in result["failures"]:
            print(f"- {failure}", flush=True)
    return 0 if result["passed"] else 1


if __name__ == "__main__":
    def interrupted(_number, _frame):
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, interrupted)
    raise SystemExit(main())
