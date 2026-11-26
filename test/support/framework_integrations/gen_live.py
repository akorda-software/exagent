"""Generate and exercise a locked Phoenix consumer against private PostgreSQL."""
import getpass
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile


def rename_host(source):
    return source.replace("ChatHost", "SupportSaaS").replace("chat_host", "support_saas")


def qualify(args, root):
    work = Path(tempfile.mkdtemp(prefix="gen-live-", dir=args.artifacts_parent)).resolve()
    print(work, flush=True)
    consumer, core, data = work / "consumer", work / "core", work / "pg"
    base = args.base_project.resolve(strict=True)
    pg = args.pg_bin.resolve(strict=True)
    for name in ("mix.exs", "README.md", "lib", "priv", "docs"):
        src, dest = base / name, core / name
        if src.is_dir():
            shutil.copytree(src, dest)
        else:
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src, dest)
    skeleton = root / "test/fixtures/phx_skeleton"
    for source in skeleton.rglob("*.source"):
        dest = consumer / rename_host(str(source.relative_to(skeleton).with_suffix("")))
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_text(rename_host(source.read_text()))

    mix = work / "mix"
    shutil.copytree(os.environ["MIX_ARCHIVES"], mix / "archives")
    shutil.copy2(os.environ["MIX_REBAR3"], mix / "rebar3")
    env = dict(PATH=os.environ["PATH"], HOME=str(work), LANG="C.UTF-8", MIX_ENV="test",
               MIX_HOME=str(mix), MIX_ARCHIVES=str(mix / "archives"), MIX_REBAR3=str(mix / "rebar3"),
               HEX_HOME=str(work / "hex"), REBAR_CACHE_DIR=str(work / "rebar"),
               HEX_CACERTS_PATH="/etc/ssl/certs/ca-certificates.crt", ERL_FLAGS="+S 4:4",
               EXAGENT_OFFLINE="1", EXAGENT_FRAMEWORK_CORE=str(core), PGUSER=getpass.getuser())
    report = {"passed": False, "commands": [], "consumer_lock_sha256": checksum(consumer / "mix.lock")}

    def command(label, argv, timeout=120, *, expected=0, diagnostic=None):
        log = work / (label + ".log")
        with log.open("wb") as output:
            result = subprocess.run(argv, cwd=consumer, env=env, stdout=output,
                                    stderr=subprocess.STDOUT, timeout=timeout)
        report["commands"].append(dict(argv=list(map(str, argv)), exit=result.returncode,
                                       expected_exit=expected, log=log.name, sha256=checksum(log)))
        print(label, result.returncode, flush=True)
        if result.returncode != expected:
            raise RuntimeError(f"{label} exited {result.returncode}, expected {expected}: {log}")
        if diagnostic and diagnostic not in log.read_text():
            raise RuntimeError(f"{label} did not report {diagnostic!r}: {log}")

    try:
        command("dependencies", ["mix", "deps.get", "--check-locked"], 300)
        command("compile-deps", ["mix", "deps.compile"], 600)
        command("missing-install", ["mix", "exagent.gen.live", "Chat", "--yes"],
                expected=1, diagnostic="Run mix exagent.install first")
        command("unknown-repo", ["mix", "exagent.install", "--repo", "Unknown.Repo", "--yes"],
                expected=1, diagnostic="Unknown Ecto Repo: Unknown.Repo")
        command("install", ["mix", "exagent.install", "--yes"])
        generate = ["mix", "exagent.gen.live", "Chat", "--model", "test", "--yes"]
        command("generate", generate)
        def sources():
            return {str(p.relative_to(consumer)): checksum(p) for directory in ("config", "lib", "test", "priv")
                    for p in (consumer / directory).rglob("*") if p.is_file()}
        report["generated"] = sources()
        golden = root / "test/fixtures/gen_live/golden/auth"
        expected = {rename_host(str(path.relative_to(golden).with_suffix("")))
                    for directory in ("lib", "test") for path in (golden / directory).rglob("*.source")}
        missing = sorted(expected - report["generated"].keys())
        misplaced = sorted(path for path in report["generated"]
                           if Path(path).parts[1] in ("support_saa_s", "support_saa_s_web"))
        if missing or misplaced:
            raise ValueError(f"generated paths differ: missing={missing}, misplaced={misplaced}")
        command("repeat-install", ["mix", "exagent.install", "--yes"])
        command("repeat-generate", generate)
        if sources() != report["generated"]:
            raise ValueError("repeated generation changed the consumer")
        for name in ("admission_remount_test.exs", "stream_replay_test.exs"):
            test = root / "test/support/framework_integrations" / (name + ".source")
            (consumer / "test/support_saas_web" / name).write_text(rename_host(test.read_text()))
        command("compile", ["mix", "compile", "--force", "--warnings-as-errors"])
        hooks = consumer / "_build/test/phoenix-colocated/support_saas/SupportSaaSWeb.ChatLive.Show"
        (admission_hook,) = hooks.glob("*.js")
        command("browser-admission", ["node", root / "test/support/framework_integrations/admission_hook_test.mjs",
                                      admission_hook])
        command("postgres-version", [pg / "postgres", "--version"])
        command("initdb", [pg / "initdb", "-D", data, "--auth=trust", "--no-locale", "--encoding=UTF8"])
        command("postgres-start", [pg / "pg_ctl", "-D", data, "-l", work / "postgres.log", "-w",
                                   "-o", "-c listen_addresses='' -c unix_socket_directories=. -c unix_socket_permissions=0700", "start"])
        command("tests", ["mix", "test", "--warnings-as-errors", "--seed", "0"])
        # Compile the no-auth golden with the production guard in a separate VM.
        local_agent = root / "test/fixtures/gen_live/golden/no_auth/lib/chat_host/agents/chat.ex.source"
        local_source = work / "no-auth-chat.ex"
        local_source.write_text(rename_host(local_agent.read_text()))
        command("no-auth-production", ["mix", "run", "--no-start", "-e", """
          Mix.env(:prod)
          Code.compiler_options(ignore_module_conflict: true)
          Code.compile_file(hd(System.argv()))
          blocked = try do
            SupportSaaS.Agents.Chat.namespace(:local)
          rescue
            e in RuntimeError -> e.message
          end
          "Unauthenticated chat is disabled in production" = blocked
          Application.put_env(:support_saas, :allow_unauthenticated_chat, true)
          "local" = SupportSaaS.Agents.Chat.namespace(:local)
        """, "--", local_source])
        report["passed"] = True
    finally:
        if (data / "postmaster.pid").exists():
            command("postgres-stop", [pg / "pg_ctl", "-D", data, "-m", "fast", "-w", "stop"])
        report["cleanup"] = not (data / "postmaster.pid").exists()
        (work / "report.json").write_text(json.dumps(report, indent=2) + "\n")
    return 0 if report["passed"] and report["cleanup"] else 1


def checksum(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()
