#!/usr/bin/env python3
"""Capture one blind Codex CLI submission per prepared task."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import nullcontext
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time

from isolation import codex_namespace, mix_env, postgres, tool_roots
from run import EXTRA, seed_legacy


DATABASE_TASKS = {task for task, starter in EXTRA.items() if starter != "starter"}
MODELS = {"gpt-6-luna": "low", "gpt-6.2-sol": "medium"}


def profile(env, database):
    paths = {
        ":minimal": "read", ":project_roots": "write", ":tmpdir": "write", "/opt/codex": "read",
        **{str(path): "read" for path in tool_roots(env)},
    }
    if database:
        paths[str(database[0])] = "read"
    filesystem = ", ".join(f"{json.dumps(path)}={json.dumps(access)}" for path, access in paths.items())
    result = ["-c", f"permissions.blind.filesystem={{{filesystem}}}"]
    if database:
        # Linux gates AF_UNIX in managed network mode. Only the workspace's
        # disposable PostgreSQL socket is mounted into this namespace.
        result += [
            "--enable", "network_proxy",
            "-c", "permissions.blind.network.enabled=true",
            "-c", "permissions.blind.network.domains={}",
            "-c", "permissions.blind.network.allow_upstream_proxy=false",
            "-c", "permissions.blind.network.dangerously_allow_all_unix_sockets=true",
        ]
    else:
        result += ["-c", "permissions.blind.network.enabled=false"]
    return result


def usage_from(log):
    usage = {}
    session = None
    errors = []
    completions = 0
    for line in log.read_text(errors="replace").splitlines():
        try:
            event = json.loads(line)
        except json.JSONDecodeError:
            continue
        if event.get("type") == "thread.started":
            session = event["thread_id"]
        elif event.get("type") == "turn.completed":
            completions += 1
            for key, value in event.get("usage", {}).items():
                if type(value) is int:
                    usage[key] = usage.get(key, 0) + value
        elif event.get("type") in {"turn.failed", "error"}:
            errors.append(event.get("error", event.get("message")))
    return dict(session_id=session, usage=usage or None, turn_completions=completions, errors=errors)


def codex_env(auth, database=None):
    env = mix_env(database=database)
    # Each app has an independent build tree. Mix's OS lock uses TCP loopback.
    env["MIX_OS_CONCURRENCY_LOCK"] = "0"
    if "CODEX_HOME" in os.environ:
        env["CODEX_HOME"] = str(auth.parent)
    return env


def preflight(app, executable, auth):
    env = codex_env(auth)
    permissions = profile(env, None)
    with tempfile.TemporaryDirectory(prefix="ns-", dir=app.parent.parent) as root:
        binary = codex_namespace(app, env, None, executable, auth, root)
        login = subprocess.run([*binary, "login", "status"], env=env, text=True,
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=30, check=True)
        if "Logged in using ChatGPT" not in login.stdout:
            raise ValueError("The trial requires Codex CLI authenticated through ChatGPT")

        probe = (
            "test -r TASK.md && test -r AGENTS.md && test ! -r \"$1\" && "
            "test ! -e \"$2\" && test ! -e \"$3\" && "
            "printf '%s' 'int main(void) { return 0; }' | cc -x c - -o /tmp/scorecard-cc && "
            "/tmp/scorecard-cc && mix --version && "
            "elixir -e 'Mix.start(); Mix.Sync.Lock.with_lock(\"scorecard\", fn -> :ok end)'"
        )
        subprocess.run(
            [*binary, "sandbox", "-P", "blind", "-C", str(app), *permissions, "--",
             "sh", "-c", probe, "scorecard-isolation", auth, Path(__file__).resolve(),
             app.parent.parent / "starter"],
            env=env, check=True, timeout=30,
        )


def attempt(args, task, executable, auth, logs):
    app = args.work / "submissions" / task
    context = (postgres(args.work, args.pg_bin, args.pg_port, logs / f"{task}.postgres.log")
               if task in DATABASE_TASKS else nullcontext(None))
    log = logs / f"{task}.jsonl"
    started = time.monotonic()
    with context as db, tempfile.TemporaryDirectory(prefix="ns-", dir=args.work) as root:
        if task == "upgrade-2.3":
            seed_legacy(app, db, logs / f"{task}.seed.log")
        env = codex_env(auth, db)
        permissions = profile(env, db)
        binary = codex_namespace(app, env, db, executable, auth, root)
        command = [
            *binary, "-a", "never", "exec", "--ephemeral",
            "--ignore-user-config", "--ignore-rules", "--skip-git-repo-check",
            "-m", args.model, "-c", f'model_reasoning_effort="{MODELS[args.model]}"',
            "-c", 'web_search="disabled"', "-c", 'default_permissions="blind"', *permissions,
            "--disable", "plugins", "--disable", "remote_plugin", "--disable", "skill_mcp_dependency_install",
            "--json", "-C", str(app), "-",
        ]
        with log.open("xb") as output, (logs / f"{task}.stderr").open("wb") as stderr:
            try:
                run = subprocess.run(command, env=env, input=(app / "TASK.md").read_bytes(),
                                     stdout=output, stderr=stderr, timeout=args.timeout)
                status = run.returncode
            except subprocess.TimeoutExpired:
                status = 124
    receipt = dict(model=args.model, effort=MODELS[args.model], exit_code=status,
                   wall_seconds=round(time.monotonic() - started, 1), **usage_from(log))
    (logs / f"{task}.receipt.json").write_text(json.dumps(receipt, indent=2) + "\n")
    print(f"{args.model} {task}: {status} after {receipt['wall_seconds']} s, {receipt['usage']}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("work", type=lambda value: Path(value).resolve(strict=True))
    parser.add_argument("--model", choices=MODELS, required=True)
    parser.add_argument("--task", action="append", help="limit execution to this prepared task")
    parser.add_argument("--jobs", type=int, default=2)
    parser.add_argument("--timeout", type=int, default=600)
    parser.add_argument("--pg-bin", type=lambda value: Path(value).resolve(strict=True))
    parser.add_argument("--pg-port", type=int, default=55803)
    args = parser.parse_args()
    submissions = args.work / "submissions"
    available = {path.name for path in submissions.iterdir() if (path / "TASK.md").is_file()}
    tasks = args.task or sorted(available)
    if not tasks or len(set(tasks)) != len(tasks) or not set(tasks) <= available:
        parser.error("supply unique prepared tasks")
    if DATABASE_TASKS.intersection(tasks) and not args.pg_bin:
        parser.error("--pg-bin is required for database tasks")
    binary = shutil.which("codex")
    if not binary:
        parser.error("codex is not on PATH")
    executable = Path(binary).resolve(strict=True)
    auth = Path(os.environ.get("CODEX_HOME", Path.home() / ".codex")) / "auth.json"
    auth = auth.resolve(strict=True)
    logs = args.work / "agent-logs"
    logs.mkdir(exist_ok=True)
    if any((logs / f"{task}.jsonl").exists() for task in tasks):
        parser.error("an attempt already exists for one of the selected tasks")

    preflight(submissions / tasks[0], executable, auth)
    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
        list(pool.map(lambda name: attempt(args, name, executable, auth, logs), tasks))


if __name__ == "__main__":
    main()
