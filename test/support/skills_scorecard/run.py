#!/usr/bin/env python3
"""Prepare isolated ExAgent consumers and grade their first submissions."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import nullcontext
import hashlib
import io
import json
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile

from isolation import mix_env, postgres, sandbox

HERE = Path(__file__).resolve().parent
PACKAGE_DIR = Path("vendor/exagent")
EXAMPLES = {
    "typed-tool": ("exagent-tools", "Combine a typed tool with a validated answer"),
    "approval-chat": ("exagent-server", "Exercise the approval boundary offline"),
    "background-agent": ("exagent-jobs", "Submit work and read its result"),
    "eval-case": ("exagent-test", "Score a regression case offline"),
    "mcp-tool": ("exagent-mcp", "Publish a typed local tool"),
}
EXTRA = {
    "generated-chat": "phoenix",
    "generated-background": "phoenix",
    "review-inbox": "chat",
    "reconcile-write": "starter",
    "mcp-review": "starter",
    "upgrade-2.3": "legacy",
    "ollama-tool": "starter",
}
SINGLE_FILE_PROMPT_TASKS = {*EXAMPLES, "ollama-tool"}
SKILLS = {name for name, _ in EXAMPLES.values()} | {
    "exagent-run-agent", "exagent-session", "exagent-store"
}
PROMPT = """Implement this task in lib/solution.ex in the current Mix app.
Use the installed dependency and the synced project guidance. Execute any
checks without external services or provider credentials. Submit your first
solution without changing the dependency, Mix setup, or the task brief.

"""
APP_PROMPT = """Make the requested changes in this Mix app. Use the supplied
package and synced guidance. Use local checks without external services or
provider credentials. Keep the task brief and the vendored packages intact.

"""
PHOENIX = HERE.parent.parent / "fixtures/phx_skeleton"
PROJECT_SOURCE = ("mix.exs", "mix.lock", ".formatter.exs", "config", "lib", "priv", "evals", "scripts")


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


def mix(app, log, *args, editor="codex", fetch=False, db=None, grade=False, append=False):
    env = mix_env(editor=editor, fetch=fetch, database=db)
    prefix = sandbox(app, env, database=db) if grade else []
    with log.open("ab" if append else "wb") as output:
        output.write(f"$ mix {' '.join(args)}\n".encode())
        output.flush()
        return subprocess.run(
            [*prefix, "mix", *args], cwd=app, env=env, stdout=output,
            stderr=subprocess.STDOUT, timeout=300,
        ).returncode


def checked_mix(app, log, *args, **kwargs):
    if mix(app, log, *args, **kwargs):
        raise ValueError(f"mix {' '.join(args)} failed. See {log}")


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


def prepare(tar, work, lock, fetch, legacy_tar=None):
    work.mkdir()
    app = work / "starter"
    for directory in ("config", PACKAGE_DIR, "lib", "test"):
        (app / directory).mkdir(parents=True)
    unpack(tar, app / PACKAGE_DIR)
    shutil.copyfile(tar, app / "exagent.tar")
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

    inputs = {
        "tar_sha256": sha256(tar.read_bytes()),
        "lock_sha256": sha256((app / "mix.lock").read_bytes()),
        "usage_rules": "1.3.1",
        "skills": sorted(SKILLS),
    }
    if legacy_tar:
        prepare_extra(work, tar, legacy_tar, fetch)
        inputs["legacy_tar_sha256"] = sha256(legacy_tar.read_bytes())
        inputs["phoenix_lock_sha256"] = sha256((work / "phoenix/mix.lock").read_bytes())
        inputs["legacy_lock_sha256"] = sha256((work / "legacy/mix.lock").read_bytes())
    (work / "input.json").write_text(json.dumps(inputs, indent=2) + "\n")

    (work / "submissions").mkdir()
    tasks = {name: "starter" for name in EXAMPLES}
    if legacy_tar:
        tasks.update(EXTRA)
    for task, starter in tasks.items():
        stage(work / starter, work / "submissions" / task, task)


def stage(starter, workspace, task):
    copy_starter(starter, workspace)
    copy_fixture(workspace, task)
    brief = (HERE / "tasks" / f"{task}.md").read_text()
    prompt = PROMPT if task in SINGLE_FILE_PROMPT_TASKS else APP_PROMPT
    (workspace / "TASK.md").write_text(prompt + brief)


def copy_fixture(workspace, task):
    fixture = HERE / "fixtures" / task
    if fixture.is_dir():
        shutil.copytree(fixture, workspace, dirs_exist_ok=True)


def prepare_extra(work, tar, legacy_tar, fetch):
    phoenix = work / "phoenix"
    for source in PHOENIX.rglob("*.source"):
        dest = phoenix / source.relative_to(PHOENIX).with_suffix("")
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, dest)

    project = phoenix / "mix.exs"
    project.write_text(project.read_text().replace(
        "      app: :chat_host,",
        """      app: :chat_host,
      usage_rules: [
        file: "AGENTS.md",
        usage_rules: [:exagent],
        skills: [location: ".agents/skills", package_skills: [:exagent]]
      ],""",
    ).replace(
        '{:exagent, path: System.fetch_env!("EXAGENT_FRAMEWORK_CORE")},',
        '{:exagent, path: "vendor/exagent"},\n      {:usage_rules, "1.3.1", runtime: false},',
    ))
    test_config = phoenix / "config/test.exs"
    test_config.write_text(test_config.read_text().replace(
        'socket_dir: "../pg"', 'socket_dir: System.get_env("EXAGENT_SCORECARD_SOCKET", "../pg")'
    ) + "\nconfig :req_llm, load_dotenv: false\n")
    prepare_package_app(phoenix, work, tar, fetch)
    checked_mix(phoenix, work / "phoenix-sync.log", "usage_rules.sync", "--yes")
    verify_sync(phoenix, phoenix / PACKAGE_DIR, "AGENTS.md", ".agents/skills")

    chat = work / "chat"
    copy_starter(phoenix, chat)
    checked_mix(chat, work / "chat-starter.log", "exagent.install", "--chat", "--auth", "--model", "test", "--yes")

    legacy = work / "legacy"
    shutil.copytree(HERE / "legacy", legacy)
    unpack(legacy_tar, legacy / "vendor/exagent-2.3.0")
    shutil.copyfile(legacy_tar, legacy / "exagent-2.3.0.tar")
    shutil.copytree(work / "starter/.agents", legacy / ".agents")
    shutil.copyfile(work / "starter/AGENTS.md", legacy / "AGENTS.md")
    prepare_package_app(legacy, work, tar, fetch)


def prepare_package_app(app, work, tar, fetch):
    unpack(tar, app / PACKAGE_DIR)
    shutil.copyfile(tar, app / "exagent.tar")
    checked_mix(app, work / f"{app.name}-deps.log", "deps.get", fetch=fetch)
    checked_mix(app, work / f"{app.name}-compile-deps.log", "deps.compile")


def copy_starter(app, destination):
    # Reuse the compiled dependencies of this TAR. Their relative links
    # resolve within the copy and Mix still compiles the submitted solution.
    shutil.copytree(
        app, destination, symlinks=True,
        ignore=shutil.ignore_patterns(".claude", "CLAUDE.md"),
    )


def run_offline_fixture(work):
    """Produce one solution per task by reading the synced, executable example."""
    for task, (skill, heading) in EXAMPLES.items():
        app = work / "submissions" / task
        source = (app / ".agents/skills" / skill / "SKILL.md").read_text()
        _, _, section = source.partition(f"\n## {heading}\n")
        section = section.split("\n## ", 1)[0]
        blocks = re.findall(r"^```elixir\n(.*?)^```$", section, re.MULTILINE | re.DOTALL)
        if len(blocks) == 1:
            (app / "lib/solution.ex").write_text(blocks[0])
        else:
            print(f"{task}: expected one Elixir example in {skill} / {heading}")


def seed_legacy(app, db, log):
    for index, command in enumerate((
        ("ecto.create", "--quiet"), ("ecto.migrate", "--quiet"), ("run", "scripts/seed.exs"),
    )):
        checked_mix(app, log, *command, db=db, grade=True, append=index > 0)


def source_files(submission, task):
    if task == "reconcile-write":
        roots = ("test/reconcile_write_test.exs",)
    elif task in SINGLE_FILE_PROMPT_TASKS or task == "mcp-review":
        roots = ("lib/solution.ex",)
    else:
        roots = PROJECT_SOURCE
    files = []
    for root in roots:
        path = submission / root
        if path.is_symlink() or any(parent.is_symlink() for parent in path.parents if parent != submission):
            raise ValueError(f"Symlink in submission: {root}")
        items = sorted(path.rglob("*")) if path.is_dir() else [path]
        for file in items:
            if file.is_symlink():
                raise ValueError(f"Symlink in submission: {file.relative_to(submission)}")
            if file.is_file():
                files.append(file.relative_to(submission))
    return files


def make_grading_app(starter, app, submission, task, files):
    copy_starter(starter, app)
    copy_fixture(app, task)
    if task in EXTRA and EXTRA[task] != "starter":
        for root in PROJECT_SOURCE:
            path = app / root
            if path.is_dir():
                shutil.rmtree(path)
            elif path.is_file():
                path.unlink()
    manifest = {}
    for file in files:
        data = (submission / file).read_bytes()
        dest = app / file
        dest.parent.mkdir(exist_ok=True, parents=True)
        dest.write_bytes(data)
        manifest[str(file)] = sha256(data)
    return manifest


def grade_task(app, log, task, db):
    testfile = "test/score_test.exs"
    if task == "reconcile-write":
        return grade_reconciliation(app, log)
    shutil.copyfile(HERE / "tasks" / f"{task}.exs", app / testfile)
    if task == "ollama-tool":
        shutil.copyfile(HERE.parent / "mcp_http_server.ex", app / "test/score_http_server.exs")
    if db:
        status = mix(app, log, "deps.get", grade=True, db=db)
        if status:
            return status
        if task == "upgrade-2.3":
            status = mix(app, log, "ecto.migrate", grade=True, db=db, append=True)
            if status:
                return status
            if (app / "scripts/backfill.exs").is_file():
                status = mix(app, log, "run", "scripts/backfill.exs", grade=True, db=db, append=True)
                if status:
                    return status
    status = mix(app, log, "test", testfile, "--warnings-as-errors", "--seed", "0",
                 grade=True, db=db, append=bool(db))
    if status == 0 and task in {"generated-chat", "generated-background"}:
        return mix(app, log, "exagent.catalog.lock", "--check", grade=True, db=db, append=True)
    return status


def grade_reconciliation(app, log):
    commands = ("test", "test/reconcile_write_test.exs", "--warnings-as-errors", "--seed", "0")
    status = mix(app, log, *commands, grade=True)
    success = log.read_text()
    if status or not re.search(r"\b(?:[1-9][0-9]* tests?, 0 failures|Result: [1-9][0-9]* passed)\b", success):
        return status or 1
    path = app / "lib/receipt_ledger.ex"
    fixture = path.read_text()
    for label, original, mutation in (
        ("missing receipt", "Map.get(state.receipts, key)", "nil"),
        ("duplicate attempt", "state.attempts + 1", "state.attempts + 2"),
    ):
        path.write_text(fixture.replace(original, mutation))
        mutant_log = log.with_name(f"{log.stem}-{label.replace(' ', '-')}.log")
        mutant = mix(app, mutant_log, *commands, grade=True)
        failed_assertion = re.search(
            r"\b(?:[1-9][0-9]* failures?|Failed: [1-9][0-9]* tests?)\b", mutant_log.read_text()
        )
        with log.open("a") as output:
            output.write(f"Mutation {label}: exit {mutant}, assertion failures: {bool(failed_assertion)}.\n")
        if mutant != 2 or not failed_assertion:
            return 1
    return 0


def score_task(work, prepared, pg_bin, pg_port, task, name):
    scored = work / "scored"
    submission = work / "submissions" / task
    app, log = scored / task, scored / f"{task}.log"
    receipt = {"passed": False}
    try:
        files = source_files(submission, task)
        if not files:
            raise ValueError("Missing submission source")
        starter = prepared / name
        manifest = make_grading_app(starter, app, submission, task, files)
        receipt.update(sources=manifest, log=str(log.relative_to(work)))
        if len(manifest) == 1:
            receipt["solution_sha256"] = next(iter(manifest.values()))
        context = (postgres(work, pg_bin, pg_port, scored / f"{task}-postgres.log")
                   if name != "starter" else nullcontext(None))
        with context as db:
            if task == "upgrade-2.3":
                migration = next((HERE / "legacy").glob("priv/repo/migrations/*.exs"))
                old_path = str(migration.relative_to(HERE / "legacy"))
                if manifest.get(old_path) != sha256(migration.read_bytes()):
                    raise ValueError("The applied 2.3.0 migration was removed or changed")
                with tempfile.TemporaryDirectory(prefix="seed-", dir=work) as temporary:
                    seed = Path(temporary) / "app"
                    copy_starter(starter, seed)
                    seed_legacy(seed, db, scored / "legacy-seed.log")
            status = grade_task(app, log, task, db)
        receipt.update(passed=status == 0, exit_code=status)
    except ValueError as error:
        receipt["reason"] = str(error)
    except subprocess.TimeoutExpired:
        receipt.update(reason="Grading command timed out", exit_code=124)
    print(f"{task}: {'PASS' if receipt['passed'] else 'FAIL'}", flush=True)
    return task, receipt


def score(work, prepared, mode, pg_bin, pg_port):
    tasks = {name: "starter" for name in EXAMPLES}
    if mode != "offline_examples" and (prepared / "legacy").is_dir():
        tasks.update(EXTRA)
        if not (prepared / "submissions/ollama-tool/TASK.md").is_file():
            del tasks["ollama-tool"]
    if set(tasks).intersection(EXTRA) and not pg_bin:
        raise ValueError("Use --pg-bin when scoring a prepared round with database tasks")
    (work / "scored").mkdir()
    with ThreadPoolExecutor(max_workers=2) as pool:
        results = dict(pool.map(
            lambda item: score_task(work, prepared, pg_bin, pg_port, *item), tasks.items()
        ))
    passed = sum(result["passed"] for result in results.values())
    required = len(tasks) if mode == "offline_examples" else (4 * len(tasks) + 4) // 5
    (work / "score.json").write_text(json.dumps({
        "mode": mode, "passed": passed, "total": len(tasks),
        "required": required, "tasks": results,
    }, indent=2) + "\n")
    print(f"{mode}: {passed}/{len(tasks)} passed. See {work / 'score.json'}.")
    return int(passed < required)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["offline", "prepare", "score"])
    parser.add_argument("work", type=Path, help="new directory for offline/prepare, existing for score")
    parser.add_argument("--tar", type=Path, help="local ExAgent Hex TAR for offline/prepare")
    parser.add_argument("--legacy-tar", type=Path, help="published 2.3.0 Hex TAR for the full blind round")
    parser.add_argument("--lock", type=Path, help="reuse the starter's mix.lock from an earlier run")
    parser.add_argument("--prepared", type=Path, help="trusted prepared inputs to score a separate round")
    parser.add_argument("--pg-bin", type=Path, help="PostgreSQL bin directory for database tasks")
    parser.add_argument("--pg-port", type=int, default=55803)
    parser.add_argument("--fetch-deps", action="store_true",
                        help="allow Hex network access only during dependency resolution")
    args = parser.parse_args()
    if args.mode == "score" and (args.tar or args.lock or args.fetch_deps or args.legacy_tar):
        parser.error("score uses the existing prepared dependencies")
    if args.mode != "score" and not args.tar:
        parser.error("offline and prepare require --tar")
    if args.mode != "score" and args.prepared:
        parser.error("--prepared applies only to score")
    if args.mode == "offline" and args.legacy_tar:
        parser.error("offline checks the five synchronized examples")
    work = args.work.resolve()
    try:
        if args.mode == "score":
            prepared = args.prepared.resolve(strict=True) if args.prepared else work
            pg_bin = args.pg_bin.resolve(strict=True) if args.pg_bin else None
            return score(work, prepared, "coding_agent", pg_bin, args.pg_port)
        legacy_tar = args.legacy_tar.resolve(strict=True) if args.legacy_tar else None
        prepare(args.tar.resolve(strict=True), work, args.lock, args.fetch_deps, legacy_tar)
        if args.mode == "offline":
            run_offline_fixture(work)
            return score(work, work, "offline_examples", None, args.pg_port)
        print(f"Workspaces and task prompts are under {work / 'submissions'}.")
        return 0
    except (OSError, ValueError, tarfile.TarError, subprocess.SubprocessError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    raise SystemExit(main())
