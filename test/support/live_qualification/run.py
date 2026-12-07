"""Explicit paid opt-in; private child environment; optional in-memory dotenv.

Suites:
  qualification (default)  per-profile cases of entry.exs for one --model
  integration              test/exagent/scenarios/real_providers_test.exs for --providers
  citations                only the document citation cases for --providers
  media                    bounded OpenAI media and Anthropic Files API cases
  wave28                   bounded opt-in ExUnit provider cases for one --model
  embeddings               bounded OpenAI, Gemini and reranker cases
  pricing29                one Flex and one Priority request on OpenAI Luna
  perms30                  fixed synthetic permission cases on three direct models
  models30                 Luna Flex fallback and Gemini tool history probes
  fork31                   closed history forks on Haiku 5.5 and GPT-6 Luna
  coord32                  keyed actors and workflow recovery on Anthropic Haiku 5.5
  coordload32              concurrent coordination, private PostgreSQL and crash probes
  stress32                 long-running agent core on direct Anthropic Haiku 5.5
  toolsearch33             fixed bridge and cache reads on Haiku 5.5 and GPT-6 Luna
  evalk33                  one simulated conversation with Haiku 5.5

Only the keys of the selected providers reach the child, and they are redacted
from everything it prints. Without --live or --offline-check nothing runs.
"""

import argparse
from contextlib import nullcontext
import json
import os
import pathlib
import stat
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent
REPO = ROOT.parents[2]
KEYS = {
    "openai": "OPENAI_API_KEY",
    "anthropic": "ANTHROPIC_API_KEY",
    "google": "GOOGLE_API_KEY",
    "openrouter": "OPENROUTER_API_KEY",
}
MEDIA_PROVIDERS = {
    "whisper": "openai",
    "tts": "openai",
    "gpt_image": "openai",
    "anthropic_files": "anthropic",
}
EMBEDDING_KEYS = {
    "openai_embed": ("OPENAI_API_KEY",),
    "google_embed": ("GOOGLE_API_KEY",),
    "rerank": ("COHERE_API_KEY", "SIE_API_KEY", "SUPERLINKED_API_KEY", "ALBERT_API_KEY"),
}
ALLOWED = [
    "EXAGENT_LIVE_OPENROUTER_MODELS",
    "PATH",
    "LANG",
    "HOME",
    "MIX_HOME",
    "MIX_ARCHIVES",
    "HEX_HOME",
    "MIX_REBAR3",
    "REBAR_CACHE_DIR",
    "XDG_CACHE_HOME",
    "XDG_CONFIG_HOME",
    "MIX_BUILD_PATH",
    "MIX_DEPS_PATH",
    "ERL_FLAGS",
    "HEX_OFFLINE",
]


def provider_of(model):
    """`openai:gpt-6-luna` is a direct provider; a `vendor/slug` goes through OpenRouter."""
    return model.split(":", 1)[0] if ":" in model else "openrouter"


def read_dotenv(path, names):
    path = pathlib.Path(path)
    assert stat.S_IMODE(path.stat().st_mode) == 0o600, f"{path} must be mode 0600"
    found = {}
    for line in path.read_text().splitlines():
        line = line.strip()
        name, sep, value = line.partition("=")
        if sep and name.strip() in names:
            assert name.strip() not in found, f"{name.strip()} is defined twice in {path}"
            found[name.strip()] = value.strip().strip("\"'")
    return found


def wave28_args(args):
    parser = argparse.ArgumentParser(prog="run.py --suite wave28")
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--live", action="store_true")
    mode.add_argument("--offline-check", action="store_true")
    parser.add_argument("--model", required=True)
    parser.add_argument("--cases", required=True, type=lambda names: names.split(","))
    parser.add_argument("--artifacts", required=True)
    parser.add_argument("--budget-usd", required=True)
    parser.add_argument("--max-admissions", required=True, type=int)
    parser.add_argument("--pg-port", type=int, choices=range(1024, 65536), metavar="PORT")
    wave = parser.parse_args(args)
    needs_db = bool({"budget", "recovery"}.intersection(wave.cases))
    if wave.live and needs_db != (wave.pg_port is not None):
        parser.error("pass --pg-port for the live budget or recovery cases")
    if not wave.live and wave.pg_port:
        parser.error("offline checks do not use a database")
    return wave


def main():
    if "--live" not in sys.argv and "--offline-check" not in sys.argv:
        print(
            "No Model IO: pass --live or --offline-check explicitly.", file=sys.stderr
        )
        return 64
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--dotenv")
    parser.add_argument(
        "--suite",
        choices=[
            "qualification",
            "integration",
            "citations",
            "media",
            "wave28",
            "embeddings",
            "pricing29",
            "perms30",
            "erase30",
            "models30",
            "fork31",
            "coord32",
            "coordload32",
            "stress32",
            "toolsearch33",
            "evalk33",
        ],
        default="qualification",
    )
    parser.add_argument("--providers", default="openai")
    opts, args = parser.parse_known_args()
    cluster = nullcontext({})
    if opts.suite == "coordload32":
        from importlib.util import module_from_spec, spec_from_file_location

        pg = argparse.ArgumentParser(add_help=False)
        pg.add_argument("--pg-bin")
        pgopts, args = pg.parse_known_args(args)
        cases = args[args.index("--cases") + 1].split(",") if "--cases" in args else None
        if cases is None or "topology_crash_pg" in cases:
            if not pgopts.pg_bin:
                pg.error("topology_crash_pg requires --pg-bin pointing to PostgreSQL 18")
            spec = spec_from_file_location("private_pg", ROOT.parent / "postgres_acceptance/run.py")
            module = module_from_spec(spec)
            spec.loader.exec_module(module)
            cluster = module.private_pg18(pgopts.pg_bin)
    live = "--live" in args
    assert not (live and "--offline-check" in args)
    # The child runs from the repository root: paths are the caller's.
    for flag in ("--artifacts", "--catalog"):
        if flag in args:
            i = args.index(flag) + 1
            args[i] = str(pathlib.Path(args[i]).resolve())
    assert live or not opts.dotenv, "offline checks never load dotenv"

    wave = None
    if opts.suite == "wave28":
        wave = wave28_args(args)
        providers = [provider_of(wave.model)]
        assert providers[0] in KEYS
        assert not live or opts.dotenv, "live wave28 requires --dotenv"
    elif opts.suite == "pricing29":
        providers = ["openai"]
        assert not live or opts.dotenv, "live pricing29 requires --dotenv"
    elif opts.suite == "perms30":
        providers = ["openai", "anthropic", "google"]
        assert not live or opts.dotenv, "live perms30 requires --dotenv"
    elif opts.suite == "erase30":
        providers = ["anthropic"]
        assert not live or opts.dotenv, "live erase30 requires --dotenv"
    elif opts.suite == "models30":
        providers = ["openai", "google"]
        assert not live or opts.dotenv, "live models30 requires --dotenv"
    elif opts.suite == "fork31":
        providers = ["anthropic", "openai"]
        assert not live or opts.dotenv, "live fork31 requires --dotenv"
    elif opts.suite == "toolsearch33":
        providers = ["anthropic", "openai"]
        assert not live or opts.dotenv, "live toolsearch33 requires --dotenv"
    elif opts.suite in ("coord32", "coordload32", "stress32", "evalk33"):
        providers = ["anthropic"]
        assert not live or opts.dotenv, f"live {opts.suite} requires --dotenv"
    elif opts.suite in ("integration", "citations"):
        supported = KEYS if opts.suite == "integration" else ("openai", "anthropic", "google")
        providers = [p.strip() for p in opts.providers.split(",") if p.strip()]
        assert providers and all(p in supported for p in providers), f"--providers from {sorted(supported)}"
        assert args in (["--live"], ["--offline-check"]), f"{opts.suite} takes no other arguments"
    elif opts.suite in ("media", "embeddings"):
        supported = MEDIA_PROVIDERS if opts.suite == "media" else EMBEDDING_KEYS
        cases = (
            args[args.index("--cases") + 1].split(",")
            if "--cases" in args
            else list(supported)
        )
        assert cases and len(cases) == len(set(cases))
        assert all(case in supported for case in cases), (
            f"--cases from {', '.join(supported)}"
        )
        assert live is False or opts.dotenv, f"live {opts.suite} requires --dotenv"
        if opts.suite == "media":
            providers = sorted({MEDIA_PROVIDERS[case] for case in cases})
    else:
        assert "--model" in args, "--model is required"
        providers = [provider_of(args[args.index("--model") + 1])]
        assert providers[0] in KEYS

    env = {k: os.environ[k] for k in ALLOWED if k in os.environ}
    env.update({"MIX_ENV": "test", "EXAGENT_OFFLINE": "1"})
    secrets = []
    if live and opts.suite == "embeddings":
        available = read_dotenv(opts.dotenv, {key for case in cases for key in EMBEDDING_KEYS[case]})
        for case in cases:
            key = next((key for key in EMBEDDING_KEYS[case] if available.get(key)), None)
            if key is None:
                print(f"{case} requires one of {', '.join(EMBEDDING_KEYS[case])} in --dotenv.",
                      file=sys.stderr)
                return 64
            env[key] = available[key]
            secrets.append(available[key])
    elif live:
        names = [KEYS[p] for p in providers]
        values = {} if opts.suite in ("media", "wave28", "pricing29", "perms30", "erase30", "models30", "fork31", "coord32", "coordload32", "stress32", "toolsearch33", "evalk33") else {
            n: os.environ[n] for n in names if os.environ.get(n)
        }
        missing = [n for n in names if n not in values]
        if missing and opts.dotenv:
            values.update({n: v for n, v in read_dotenv(opts.dotenv, missing).items() if v})
        missing = [n for n in names if n not in values]
        assert not missing, f"missing {', '.join(missing)}; use the environment or --dotenv"
        env.update(values)
        secrets = list(values.values())

    if wave:
        env["EXAGENT_G3_W28"] = json.dumps(vars(wave))
        if wave.pg_port:
            del env["EXAGENT_OFFLINE"]
            env["EXAGENT_PG_PORT"] = str(wave.pg_port)
        command = [
            "mix", "test", "--only", "g3w28", "--seed", "0", "--warnings-as-errors",
            "test/exagent/scenarios/real_providers_test.exs",
        ]
    elif opts.suite in ("integration", "citations"):
        # Offline: compile and skip every case (no keys reach the child).
        env["EXAGENT_LIVE_PROVIDERS"] = ",".join(providers)
        filters = ["--include", "integration"]
        if opts.suite == "citations":
            env["EXAGENT_LIVE_CITATIONS"] = "1"
            filters = ["--only", "citations"]
        command = [
            "mix",
            "test",
            *filters,
            "test/exagent/scenarios/real_providers_test.exs",
        ]
    else:
        entry = {
            "media": "media.exs",
            "embeddings": "embeddings.exs",
            "pricing29": "pricing29.exs",
            "perms30": "perms30.exs",
            "erase30": "erase30.exs",
            "models30": "models30.exs",
            "fork31": "fork31.exs",
            "coord32": "coord32.exs",
            "coordload32": "coordload32.exs",
            "stress32": "stress32.exs",
            "toolsearch33": "toolsearch33.exs",
            "evalk33": "evalk33.exs",
        }.get(opts.suite, "entry.exs")
        command = ["mix", "run", str(ROOT / entry), *args]

    with cluster as pg_env:
        result = subprocess.run(
            command, cwd=REPO, env={**env, **pg_env}, capture_output=True, text=True, timeout=1800
        )
    output = result.stdout + result.stderr
    for secret in secrets:
        output = output.replace(secret, "[REDACTED]")
    if "--artifacts" in args:
        artifact = pathlib.Path(args[args.index("--artifacts") + 1])
        if artifact.is_dir():
            # Do not overwrite a prior execution's log when directory reuse is rejected.
            log = artifact / "process.log"
            if not log.exists():
                log.write_text(output)
    print(output)
    return result.returncode


if __name__ == "__main__":
    sys.exit(main())
