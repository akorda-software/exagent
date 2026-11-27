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

    def prepare_phoenix(target, installed=True):
        for source in skeleton.rglob("*.source"):
            dest = target / rename_host(str(source.relative_to(skeleton).with_suffix("")))
            dest.parent.mkdir(parents=True, exist_ok=True)
            content = rename_host(source.read_text())
            if not installed and dest == target / "mix.exs":
                content = "".join(line for line in content.splitlines(keepends=True)
                                  if not line.lstrip().startswith(("{:igniter,", "{:exagent,")))
            dest.write_text(content)

    prepare_phoenix(consumer)

    mix = work / "mix"
    shutil.copytree(os.environ["MIX_ARCHIVES"], mix / "archives")
    shutil.copy2(os.environ["MIX_REBAR3"], mix / "rebar3")
    hex_cache = Path(os.environ.get("HEX_HOME", Path.home() / ".hex"))
    if (hex_cache / "packages/hexpm").is_dir():
        shutil.copytree(hex_cache / "packages/hexpm", work / "hex/packages/hexpm")
    if (hex_cache / "cache.ets").is_file():
        (work / "hex").mkdir(exist_ok=True)
        shutil.copy2(hex_cache / "cache.ets", work / "hex/cache.ets")

    env = dict(PATH=os.environ["PATH"], HOME=str(work), LANG="C.UTF-8", MIX_ENV="test",
               MIX_HOME=str(mix), MIX_ARCHIVES=str(mix / "archives"), MIX_REBAR3=str(mix / "rebar3"),
               HEX_HOME=str(work / "hex"), REBAR_CACHE_DIR=str(work / "rebar"),
               HEX_CACERTS_PATH="/etc/ssl/certs/ca-certificates.crt", ERL_FLAGS="+S 4:4",
               EXAGENT_OFFLINE="1", EXAGENT_FRAMEWORK_CORE=str(core), PGUSER=getpass.getuser(),
               PGPORT=str(args.pg_port))
    if "HEX_OFFLINE" in os.environ:
        env["HEX_OFFLINE"] = os.environ["HEX_OFFLINE"]
    report = {"passed": False, "commands": [], "consumer_lock_sha256": checksum(consumer / "mix.lock")}

    def command(label, argv, timeout=120, *, cwd=consumer, expected=0, diagnostic=None, mix_env=None):
        log = work / (label + ".log")
        command_env = env if mix_env is None else {**env, "MIX_ENV": mix_env}
        with log.open("wb") as output:
            result = subprocess.run(argv, cwd=cwd, env=command_env, stdout=output,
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
        command("compile-install", ["mix", "compile", "--warnings-as-errors"])
        directories = ("config", "lib", "test", "priv")
        installed = work / "installed"
        for directory in directories:
            shutil.copytree(consumer / directory, installed / directory)

        generate = ["mix", "exagent.gen.live", "Chat", "--model", "test", "--yes"]
        background = ["mix", "exagent.gen.agent", "Billing.Refunds", "--durable", "--yes"]
        approvals = ["mix", "exagent.gen.approvals", "--yes"]

        def sources(host=consumer):
            return {str(p.relative_to(host)): checksum(p) for directory in (*directories, "evals")
                    for p in (host / directory).rglob("*") if p.is_file()}

        def background_eval(label, host=consumer):
            output = work / f"{label}.json"
            command(label, ["mix", "exagent.eval", "--format", "json", "--output", output], cwd=host)
            results = json.loads(output.read_text())
            cases = [(case["case"], case["passed"]) for case in results["results"]]
            if results["mode"] != "replay" or cases != [("background:billing/refunds", True)]:
                raise ValueError(f"{label} did not replay the generated case: {output}")

        def restore_installed():
            for directory in directories:
                shutil.rmtree(consumer / directory)
                shutil.copytree(installed / directory, consumer / directory)
            if (consumer / "evals").is_dir():
                shutil.rmtree(consumer / "evals")

        def exercise_mix_host():
            plain = work / "job_host"
            command("background-mix-new", ["mix", "new", plain, "--sup"], cwd=work)
            plain_fixture = root / "test/fixtures/mix_job_skeleton"
            for source in plain_fixture.rglob("*.source"):
                dest = plain / source.relative_to(plain_fixture).with_suffix("")
                dest.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(source, dest)
            shutil.copyfile(consumer / "mix.lock", plain / "mix.lock")
            shutil.copytree(consumer / "deps", plain / "deps")
            command("background-mix-deps", ["mix", "deps.get", "--check-locked"], 300, cwd=plain)
            command("background-mix-generate", background, 600, cwd=plain)
            report["generated_mix_background"] = sources(plain)
            command("background-mix-repeat", background, cwd=plain)
            if sources(plain) != report["generated_mix_background"]:
                raise ValueError("repeated background generation changed the Mix app")
            command("background-mix-verify-lock", ["mix", "exagent.catalog.lock", "--check"], cwd=plain)
            command("background-mix-compile", ["mix", "compile", "--force", "--warnings-as-errors"], cwd=plain)
            command("background-mix-test", ["mix", "test", "--warnings-as-errors", "--seed", "0"], cwd=plain)
            background_eval("background-mix-eval", plain)

        def exercise_bootstrap():
            host = work / "bootstrap"
            prepare_phoenix(host, installed=False)
            shutil.copytree(consumer / "deps", host / "deps")
            if not list((mix / "archives").glob("igniter_new-*")):
                command("igniter-archive", ["mix", "archive.install", "hex", "igniter_new",
                                           "0.5.35", "--force"], 300, cwd=work)

            command("bootstrap-chat", ["mix", "igniter.install", f"exagent@path:{core}", "--chat",
                                       "--auth", "--yes"], 600, cwd=host)
            project = host / "mix.exs"
            installed = project.read_text()
            if "{:igniter," in installed or str(core) not in installed:
                raise ValueError("expected a temporary Igniter and the requested ExAgent source")

            before = sources(host)
            command("bootstrap-live", generate, 300, cwd=host)
            if sources(host) != before:
                raise ValueError("the chat generator changed an installed chat")
            command("bootstrap-agent", background, 300, cwd=host)
            command("bootstrap-approvals", approvals, 300, cwd=host)
            if project.read_text() != installed:
                raise ValueError("the generators changed the host dependency declarations")
            verify_paths("approvals", sources(host))
            command("bootstrap-compile", ["mix", "compile", "--warnings-as-errors", "--force"], cwd=host)

        def verify_paths(variant, generated):
            golden = (root / "test/fixtures/gen_approvals/golden" if variant == "approvals"
                      else root / "test/fixtures/gen_live/golden" / variant)
            expected = {rename_host(str(path.relative_to(golden).with_suffix("")))
                        for directory in ("lib", "test") for path in (golden / directory).rglob("*.source")}
            missing = sorted(expected - generated.keys())
            misplaced = sorted(path for path in generated
                               if Path(path).parts[1] in ("support_saa_s", "support_saa_s_web"))
            if missing or misplaced:
                raise ValueError(f"{variant} paths differ: missing={missing}, misplaced={misplaced}")

        def exercise(suffix="", no_auth=False):
            command("compile" + suffix, ["mix", "compile", "--force", "--warnings-as-errors"])
            hooks = consumer / "_build/test/phoenix-colocated/support_saas/SupportSaaSWeb.ChatLive.Show"
            (admission_hook,) = hooks.glob("*.js")
            command("browser-admission" + suffix, ["node", root / "test/support/framework_integrations/admission_hook_test.mjs",
                                                   admission_hook])
            command("tests" + suffix, ["mix", "test", "--warnings-as-errors", "--seed", "0"])

            regressions = []
            for name in ("admission_remount_test.exs", "chat_regression_test.exs", "chat_timeout_test.exs",
                         "stream_replay_test.exs", "input_pause_test.exs"):
                test = root / "test/support/framework_integrations" / (name + ".source")
                source = rename_host(test.read_text())
                if no_auth:
                    source = source.replace("setup :register_and_log_in_user", "setup do\n    %{scope: :local}\n  end")
                path = Path("test/support_saas_web") / name
                (consumer / path).write_text(source)
                regressions.append(str(path))
            command("regressions" + suffix,
                    ["mix", "test", *regressions, "--warnings-as-errors", "--seed", "0"])
            return regressions

        def exercise_approvals():
            command("approvals-generate", approvals)
            report["generated_approvals"] = sources()
            command("approvals-repeat", approvals)
            if sources() != report["generated_approvals"]:
                raise ValueError("repeated approval generation changed the consumer")
            verify_paths("approvals", report["generated_approvals"])
            command("approvals-compile", ["mix", "compile", "--force", "--warnings-as-errors"])
            command("host-precommit", ["mix", "precommit"], 600)
            command("host-dialyzer", ["mix", "dialyzer"], 600, mix_env="dev")
            command("host-credo", ["mix", "credo"], mix_env="dev")

            probes = []
            for name in ("approval_inbox_frames_test.exs", "approval_inbox_job_test.exs"):
                fixture = root / "test/support/framework_integrations" / (name + ".source")
                target = Path("test/support_saas_web") / name
                (consumer / target).write_text(rename_host(fixture.read_text()))
                probes.append(str(target))
            command("approvals-probes", ["mix", "test", *probes, "--warnings-as-errors", "--seed", "0"])

        command("generate", generate)
        command("missing-lock", ["mix", "exagent.catalog.lock", "--check"],
                expected=1, diagnostic="Run mix exagent.catalog.lock")
        command("doctor-missing-lock", ["mix", "exagent.doctor", "--model", "test", "--check-catalog-lock"],
                expected=1, diagnostic="[missing] catalog.lock")
        command("lock", ["mix", "exagent.catalog.lock"])
        command("doctor-lock", ["mix", "exagent.doctor", "--model", "test", "--check-catalog-lock"],
                diagnostic="[ok] catalog.lock")
        report["generated"] = sources()
        verify_paths("auth", report["generated"])
        command("repeat-install", ["mix", "exagent.install", "--yes"])
        command("repeat-generate", generate)
        if sources() != report["generated"]:
            raise ValueError("repeated generation changed the consumer")
        (consumer / "lib/support_saas_web/chat_live/show.ex").rename(work / "previous-show.ex")
        command("regenerate-show", generate)
        if sources() != report["generated"]:
            raise ValueError("regeneration changed other host sources")
        install_chat = ["mix", "exagent.install", "--chat", "--auth", "--model", "test", "--yes"]
        command("install-chat-auth", install_chat)
        composed = sources()
        command("repeat-install-chat-auth", install_chat)
        if sources() != composed:
            raise ValueError("repeated chat installation changed the consumer")
        command("background-phoenix-generate", background)
        report["generated_phoenix_background"] = sources()
        command("background-phoenix-repeat", background)
        if sources() != report["generated_phoenix_background"]:
            raise ValueError("repeated background generation changed the Phoenix app")
        command("background-phoenix-verify-lock", ["mix", "exagent.catalog.lock", "--check"])
        lock = json.loads((consumer / "priv/exagent/catalog.lock").read_text())
        if lock["active"]["id"] != "chat" or {entry["reference"]["id"] for entry in lock["entries"]} != {
            "chat", "background:billing/refunds"
        }:
            raise ValueError("the deployment lock does not protect both generated definitions")

        command("postgres-version", [pg / "postgres", "--version"])
        command("initdb", [pg / "initdb", "-D", data, "--auth=trust", "--no-locale", "--encoding=UTF8"])
        command("postgres-start", [pg / "pg_ctl", "-D", data, "-l", work / "postgres.log", "-w",
                                   "-o", f"-p {args.pg_port} -c listen_addresses='' "
                                   "-c unix_socket_directories=. -c unix_socket_permissions=0700", "start"])
        for regression in exercise():
            (consumer / regression).unlink()
        exercise_approvals()
        background_eval("background-phoenix-eval")
        command("doctor-store-recovery", ["mix", "exagent.doctor", "--check-store", "--check-recovery"])
        doctor = (work / "doctor-store-recovery.log").read_text()
        for row in ("[ok] store.postgres", "[ok] store.recovery", "[unverified] runtime.conversations"):
            if row not in doctor:
                raise ValueError(f"Doctor did not report {row!r}")

        exercise_mix_host()
        exercise_bootstrap()
        restore_installed()
        env["MIX_TEST_PARTITION"] = "noauth"
        command("generate-no-auth", generate + ["--no-auth"])
        command("approvals-require-auth", approvals, expected=1,
                diagnostic="with authenticated routes before generating approvals")
        command("lock-no-auth", ["mix", "exagent.catalog.lock"])
        report["generated_no_auth"] = sources()
        verify_paths("no_auth", report["generated_no_auth"])
        exercise("-no-auth", no_auth=True)
        command("no-auth-production", ["mix", "run", "--no-start", "-e", """
          Mix.env(:prod)
          Code.compiler_options(ignore_module_conflict: true)
          Code.compile_file("lib/support_saas/agents/chat.ex")
          blocked = try do
            SupportSaaS.Agents.Chat.namespace(:local)
          rescue
            e in RuntimeError -> e.message
          end
          "Unauthenticated chat is disabled in production" = blocked
          Application.put_env(:support_saas, :allow_unauthenticated_chat, true)
          "local" = SupportSaaS.Agents.Chat.namespace(:local)
        """])

        restore_installed()
        command("generate-stock", ["mix", "exagent.gen.live", "Chat", "--no-auth", "--yes"])
        command("lock-stock", ["mix", "exagent.catalog.lock"])
        command("doctor-stock", ["mix", "exagent.doctor", "--check-catalog-lock"],
                diagnostic="[ok] catalog.lock")
        command("postgres-stop", [pg / "pg_ctl", "-D", data, "-m", "fast", "-w", "stop"])
        command("ttfa", [root / "bin/ttfa", "--base-project", core, "--pg-bin", pg,
                         "--pg-port", str(args.pg_port), "--artifacts-parent", work], 900)
        report["passed"] = True
    finally:
        if (data / "postmaster.pid").exists():
            command("postgres-stop", [pg / "pg_ctl", "-D", data, "-m", "fast", "-w", "stop"])
        report["cleanup"] = not (data / "postmaster.pid").exists()
        (work / "report.json").write_text(json.dumps(report, indent=2) + "\n")
    return 0 if report["passed"] and report["cleanup"] else 1


def checksum(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()
