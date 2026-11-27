#!/usr/bin/env python3
"""Sync ExAgent coding skills from a Hex TAR and grade five consumer tasks."""

import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tarfile

HERE = Path(__file__).resolve().parent
PACKAGE_DIR = Path("vendor/exagent")
TASKS = {
    "typed-tool": ("exagent-tools", "Combine a typed tool with a validated answer"),
    "approval-chat": ("exagent-server", "Exercise the approval boundary offline"),
    "background-agent": ("exagent-jobs", "Submit work and read its result"),
    "eval-case": ("exagent-test", "Score a regression case offline"),
    "mcp-tool": ("exagent-mcp", "Publish a typed local tool"),
}
SKILLS = {name for name, _ in TASKS.values()} | {
    "exagent-run-agent", "exagent-session", "exagent-store"
}
PROMPT = """Implement this task in lib/solution.ex in the current Mix app.
Use the installed dependency and the synced project guidance. Execute any
checks without external services or provider credentials. Submit your first
solution without changing the dependency, Mix setup, or the task brief.

"""


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def unpack(tar, destination):
    with tarfile.open(tar, "r:") as archive:
        version = archive.extractfile("VERSION").read()
        metadata = archive.extractfile("metadata.config").read()
        contents = archive.extractfile("contents.tar.gz").read()
        checksum = archive.extractfile("CHECKSUM").read().strip().decode().lower()
    if sha256(version + metadata + contents) != checksum:
        raise ValueError("The Hex package checksum does not match")

    with tarfile.open(fileobj=io.BytesIO(contents), mode="r:gz") as archive:
        members = archive.getmembers()
        if any(not (member.isfile() or member.isdir()) for member in members):
            raise ValueError("The Hex package must contain regular files and directories")
        archive.extractall(destination, filter="data")


def mix(app, log, *args, editor="codex", fetch=False):
    tooling = (
        "PATH", "HOME", "LANG", "LC_ALL", "MIX_HOME", "MIX_ARCHIVES", "MIX_REBAR3",
        "HEX_HOME", "HEX_CACERTS_PATH", "REBAR_CACHE_DIR",
    )
    env = {key: os.environ[key] for key in tooling if key in os.environ}
    env.update(
        MIX_ENV="test",
        MIX_TARGET="host",
        ERL_FLAGS="+S 2:2",
        EXAGENT_OFFLINE="1",
        EXAGENT_SKILLS_EDITOR=editor,
        HEX_OFFLINE="0" if fetch else "1",
    )
    with log.open("wb") as output:
        return subprocess.run(
            ["mix", *args], cwd=app, env=env, stdout=output,
            stderr=subprocess.STDOUT, timeout=300,
        ).returncode


def verify_doc_paths(package, source, origin):
    for path in re.findall(r"`([^ `]+\.md)(?:#[^`]*)?`", source):
        if "/docs/" in path or path.startswith("docs/"):
            if not path.startswith("docs/") or not (package / path).is_file():
                raise ValueError(f"{origin} references an unavailable guide: {path}")


def verify_sync(app, package, guide, location):
    rules = (package / "usage-rules.md").read_text().strip()
    if rules not in (app / guide).read_text():
        raise ValueError(f"{guide} is missing the package's usage rules")
    verify_doc_paths(package, rules, guide)

    installed = {path.parent.name for path in (app / location).glob("*/SKILL.md")}
    if installed != SKILLS:
        raise ValueError(f"{location} unexpectedly contains {sorted(installed)}")

    for name in sorted(SKILLS):
        source = (package / "usage-rules/skills" / name / "SKILL.md").read_text()
        skill = (app / location / name / "SKILL.md").read_text()
        _, frontmatter, body = source.split("---\n", 2)
        if f"name: {name}\n" not in frontmatter or body.strip() not in skill:
            raise ValueError(f"{location}/{name}/SKILL.md differs from the packaged skill")
        if "managed-by: usage-rules" not in skill:
            raise ValueError(f"{location}/{name}/SKILL.md is missing the sync marker")
        verify_doc_paths(package, body, name)


def prepare(tar, work, lock, fetch):
    work.mkdir()
    app = work / "starter"
    for directory in ("config", PACKAGE_DIR, "lib", "test"):
        (app / directory).mkdir(parents=True)
    unpack(tar, app / PACKAGE_DIR)
    shutil.copyfile(HERE / "mix.exs.source", app / "mix.exs")
    if lock:
        shutil.copyfile(lock, app / "mix.lock")
    (app / "config/config.exs").write_text("import Config\nconfig :req_llm, load_dotenv: false\n")
    (app / "test/test_helper.exs").write_text("ExUnit.start()\n")

    if mix(app, work / "deps.log", "deps.get", fetch=fetch):
        raise ValueError(f"Dependency resolution failed. See {work / 'deps.log'}")

    path_log = work / "dependency-root.log"
    if mix(app, path_log, "run", "--no-start",
           "-e", "IO.puts(Map.fetch!(Mix.Project.deps_paths(), :exagent))"):
        raise ValueError(f"Cannot locate the package. See {path_log}")

    package = Path(path_log.read_text().splitlines()[-1])
    if package != app / PACKAGE_DIR or (app / "deps/exagent").exists():
        raise ValueError(f"Expected the package outside the default deps path, got {package}")

    layouts = [
        ("claude", "CLAUDE.md", ".claude/skills"),
        ("codex", "AGENTS.md", ".agents/skills"),
    ]
    for editor, guide, location in layouts:
        log = work / f"sync-{editor}.log"
        if mix(app, log, "usage_rules.sync", "--yes", editor=editor):
            raise ValueError(f"UsageRules sync failed. See {log}")
        verify_sync(app, package, guide, location)
    print(f"UsageRules 1.3.1 synced the rules and {len(SKILLS)} skills in both layouts.")

    (work / "input.json").write_text(json.dumps({
        "tar_sha256": sha256(tar.read_bytes()),
        "lock_sha256": sha256((app / "mix.lock").read_bytes()),
        "usage_rules": "1.3.1",
        "skills": sorted(SKILLS),
    }, indent=2) + "\n")

    (work / "submissions").mkdir()
    for task in TASKS:
        workspace = work / "submissions" / task
        copy_starter(app, workspace)
        brief = (HERE / "tasks" / f"{task}.md").read_text()
        (workspace / "TASK.md").write_text(PROMPT + brief)


def copy_starter(app, destination):
    # Reuse the compiled dependencies of this TAR. Their relative links
    # resolve within the copy and Mix still compiles the submitted solution.
    shutil.copytree(
        app, destination, symlinks=True,
        ignore=shutil.ignore_patterns(".claude", "CLAUDE.md"),
    )


def run_offline_fixture(work):
    """Produce one solution per task by reading the synced, executable example."""
    for task, (skill, heading) in TASKS.items():
        app = work / "submissions" / task
        source = (app / ".agents/skills" / skill / "SKILL.md").read_text()
        _, _, section = source.partition(f"\n## {heading}\n")
        section = section.split("\n## ", 1)[0]
        blocks = re.findall(r"^```elixir\n(.*?)^```$", section, re.MULTILINE | re.DOTALL)
        if len(blocks) == 1:
            (app / "lib/solution.ex").write_text(blocks[0])
        else:
            print(f"{task}: expected one Elixir example in {skill} / {heading}")


def score(work, mode):
    scored = work / "scored"
    scored.mkdir()
    results = {}
    for task in TASKS:
        solution = work / "submissions" / task / "lib/solution.ex"
        receipt = results[task] = {"passed": False}
        if solution.is_file() and not solution.is_symlink():
            app = scored / task
            copy_starter(work / "starter", app)
            shutil.copyfile(solution, app / "lib/solution.ex")
            shutil.copyfile(HERE / "tasks" / f"{task}.exs", app / "test/score_test.exs")
            log = scored / f"{task}.log"
            try:
                status = mix(app, log, "test", "test/score_test.exs", "--warnings-as-errors", "--seed", "0")
            except subprocess.TimeoutExpired:
                status = 124
            receipt.update(
                passed=status == 0,
                exit_code=status,
                solution_sha256=sha256((app / "lib/solution.ex").read_bytes()),
                log=str(log.relative_to(work)),
            )
        else:
            receipt["reason"] = "Missing lib/solution.ex"

        print(f"{task}: {'PASS' if receipt['passed'] else 'FAIL'}", flush=True)

    passed = sum(result["passed"] for result in results.values())
    required = len(TASKS) if mode == "offline_examples" else 4
    (work / "score.json").write_text(json.dumps({
        "mode": mode, "passed": passed, "total": len(TASKS),
        "required": required, "tasks": results,
    }, indent=2) + "\n")
    print(f"{mode}: {passed}/{len(TASKS)} passed. See {work / 'score.json'}.")
    return int(passed < required)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["offline", "prepare", "score"])
    parser.add_argument("work", type=Path, help="new directory for offline/prepare, existing for score")
    parser.add_argument("--tar", type=Path, help="local ExAgent Hex TAR for offline/prepare")
    parser.add_argument("--lock", type=Path, help="reuse the starter's mix.lock from an earlier run")
    parser.add_argument("--fetch-deps", action="store_true",
                        help="allow Hex network access only during dependency resolution")
    args = parser.parse_args()
    if args.mode == "score" and (args.tar or args.lock or args.fetch_deps):
        parser.error("score uses the existing prepared dependencies")
    if args.mode != "score" and not args.tar:
        parser.error("offline and prepare require --tar")
    work = args.work.resolve()
    try:
        if args.mode == "score":
            return score(work, "coding_agent")
        prepare(args.tar.resolve(strict=True), work, args.lock, args.fetch_deps)
        if args.mode == "offline":
            run_offline_fixture(work)
            return score(work, "offline_examples")
        print(f"Workspaces and task prompts are under {work / 'submissions'}.")
        return 0
    except (OSError, ValueError, tarfile.TarError, subprocess.SubprocessError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    raise SystemExit(main())
