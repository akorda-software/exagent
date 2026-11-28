"""Run the opt-in P1 stock tool probe against a prepared local-model endpoint."""

import argparse
from contextlib import contextmanager
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import threading
from urllib.parse import urlsplit


HERE = Path(__file__).resolve().parent
REPO = HERE.parents[2]
PROBE = HERE / "open_models.exs"
TIMEOUT = 60
CAPTURE_LIMIT = 1024 * 1024
CHUNK_SIZE = 16 * 1024
STOCK_PATH = re.compile(r"/stock/(buffered|stream)/([1-9][0-9]*)/v1/chat/completions")
PROVIDERS = {"ollama": {"ollama"}, "openai-compatible": {"vllm", "lmstudio"}}
TOOLING_ENV = """PATH HOME LANG LC_ALL MIX_HOME MIX_ARCHIVES MIX_REBAR3 HEX_HOME
REBAR_CACHE_DIR XDG_CACHE_HOME XDG_CONFIG_HOME MIX_BUILD_PATH MIX_DEPS_PATH
ERL_FLAGS HEX_OFFLINE TMPDIR""".split()


def write_json(path, value):
    path.write_text(json.dumps(value, indent=2) + "\n", encoding="utf-8")


def require_text(row, key):
    value = row.get(key)
    if not isinstance(value, str) or not value.strip():
        raise ValueError(f"missing {key}")
    return value


class Endpoint:
    def __init__(self, url, backend):
        self.url = url.rstrip("/")
        self.parts = urlsplit(self.url)
        path = self.parts.path
        if (self.parts.scheme not in ("http", "https") or not self.parts.hostname
                or self.parts.username is not None or "?" in url or "#" in url
                or any(char.isspace() or ord(char) < 32 for char in url)):
            raise ValueError("endpoint must be an HTTP(S) base URL without credentials or query")
        if backend == "ollama":
            if path not in ("", "/v1"):
                raise ValueError("use the Ollama server origin or its /v1 base")
            self.chat_path = "/v1/chat/completions"
        else:
            self.chat_path = path + "/chat/completions"
        self.key = os.environ.get("EXAGENT_OPEN_MODELS_API_KEY")
        if self.key and any(not 32 <= ord(char) < 127 for char in self.key):
            raise ValueError("invalid bytes in EXAGENT_OPEN_MODELS_API_KEY")

    @contextmanager
    def request(self, method, path, body=None, accept="application/json"):
        connect = (http.client.HTTPSConnection if self.parts.scheme == "https"
                   else http.client.HTTPConnection)
        conn = connect(self.parts.hostname, self.parts.port, timeout=TIMEOUT)
        headers = {"Accept": accept, "Accept-Encoding": "identity"}
        if body is not None:
            headers["Content-Type"] = "application/json"
        if self.key:
            headers["Authorization"] = "Bearer " + self.key
        try:
            conn.request(method, path, body, headers)
            with conn.getresponse() as response:
                yield response
        finally:
            conn.close()

    def metadata(self, path):
        with self.request("GET", path) as response:
            if response.status != 200:
                raise ValueError(f"{path} returned HTTP {response.status}")
            return json.load(response)


def load_plan(path, backend):
    plan = json.loads(path.read_text(encoding="utf-8"))
    models = plan.get("models") if isinstance(plan, dict) else None
    if not isinstance(models, list) or not models or any(not isinstance(m, dict) for m in models):
        raise ValueError("plan requires a nonempty models list")
    model_ids = set()
    for model in models:
        route = require_text(model, "route")
        provider, _, model_id = route.partition(":")
        if (provider not in PROVIDERS[backend] or not model_id
                or any(char.isspace() or ord(char) < 32 for char in route) or model_id in model_ids):
            raise ValueError(f"invalid or repeated model route {route!r}")
        model_ids.add(model_id)
        if backend == "ollama" and (":" not in model_id or model_id.endswith("-cloud")):
            raise ValueError("Ollama models require explicit local tags")
        if backend == "openai-compatible":
            require_text(model, "digest")
            require_text(model, "quantization")
    if backend == "openai-compatible":
        require_text(plan, "server_version")
    pinned = {"models": [{key: model[key] for key in ("route", "digest", "quantization")
                         if key in model} for model in models]}
    if backend == "openai-compatible":
        pinned["server_version"] = plan["server_version"]
    return pinned


def inventory(endpoint, backend, plan, preflight=True):
    if backend == "openai-compatible":
        return {"source": "operator_plan", "version": plan["server_version"], "models": [
            {key: model[key] for key in ("route", "digest", "quantization")}
            for model in plan["models"]
        ]}

    version = require_text(endpoint.metadata("/api/version"), "version")
    tags = {row["name"]: row for row in endpoint.metadata("/api/tags")["models"]}
    models = []
    for model in plan["models"]:
        model_id = model["route"].split(":", 1)[1]
        installed = tags.get(model_id)
        if not installed or not installed.get("size", 0) > 0:
            raise ValueError(f"planned local model is missing: {model_id}")
        details = installed["details"]
        quantization = require_text(details, "quantization_level")
        digest = require_text(installed, "digest")
        if preflight and (model.get("quantization", quantization) != quantization
                          or model.get("digest", digest) != digest):
            raise ValueError(f"installed model does not match the plan: {model_id}")
        models.append({"route": model["route"], "digest": digest,
                       "quantization": quantization, "size_bytes": installed["size"],
                       "parameter_size": details.get("parameter_size")})
    return {"source": "ollama_api", "version": version, "models": models}


@contextmanager
def relay(endpoint, model_id, sampling, repetitions, capture_path):
    journal_lock = threading.Lock()

    class Relay(BaseHTTPRequestHandler):
        def log_message(self, _format, *_args):
            pass

        def do_POST(self):
            stock = STOCK_PATH.fullmatch(self.path)
            if not stock and self.path != "/qualify/v1/chat/completions":
                self.send_error(404)
                return

            try:
                size = int(self.headers.get("Content-Length", "0"))
                if not 0 < size <= CAPTURE_LIMIT:
                    raise ValueError("invalid request size")
                payload = json.loads(self.rfile.read(size))
                messages = payload["messages"]
                if payload["model"] != model_id:
                    raise ValueError("unexpected model")
                capture = None
                if stock:
                    mode, sample = stock.groups()
                    if int(sample) > repetitions or payload.get("stream", False) != (mode == "stream"):
                        raise ValueError("unexpected trial")
                    followup = any(m["role"] in ("assistant", "tool") for m in messages)
                    capture = {"mode": mode, "sample": int(sample), "followup": followup,
                               "tool_results": [m for m in messages if m["role"] == "tool"]}
            except (KeyError, TypeError, ValueError):
                self.send_error(400)
                return

            payload.update(sampling)
            accept = "text/event-stream" if payload.get("stream") else "application/json"
            self.forward(json.dumps(payload).encode(), accept, capture)

        def forward(self, body, accept, capture):
            saved = bytearray()
            status = None
            complete = False
            try:
                with endpoint.request("POST", endpoint.chat_path, body, accept) as upstream:
                    status = upstream.status
                    self.send_response(status)
                    for header in ("Content-Type", "Content-Encoding", "Content-Length"):
                        if value := upstream.getheader(header):
                            self.send_header(header, value)
                    self.end_headers()
                    while chunk := upstream.read1(CHUNK_SIZE):
                        if capture is not None and status == 200 and len(saved) <= CAPTURE_LIMIT:
                            saved.extend(chunk)
                        self.wfile.write(chunk)
                    complete = upstream.length in (None, 0)
            except (OSError, http.client.HTTPException):
                if status is None:
                    self.send_error(502)
            finally:
                if capture is not None:
                    capture_limited = len(saved) > CAPTURE_LIMIT
                    capture.update(status=status, complete=complete and not capture_limited,
                                   body="" if capture_limited else saved.decode("utf-8", "replace"))
                    with journal_lock, capture_path.open("a", encoding="utf-8") as journal:
                        journal.write(json.dumps(capture) + "\n")

    class Server(ThreadingHTTPServer):
        daemon_threads = False

    with Server(("127.0.0.1", 0), Relay) as server:
        thread = threading.Thread(target=server.serve_forever)
        thread.start()
        try:
            yield f"http://127.0.0.1:{server.server_port}"
        finally:
            server.shutdown()
            thread.join()


def mix(log, *args, timeout=None):
    env = {key: os.environ[key] for key in TOOLING_ENV if key in os.environ}
    # Test config disables dotenv. Gateway routes need a key locally; only the
    # relay can add the explicitly supplied upstream credential.
    env.update(MIX_ENV="test", EXAGENT_OFFLINE="1", MIX_TARGET="host",
               OPENAI_API_KEY="exagent-local-relay", LMSTUDIO_API_KEY="exagent-local-relay")
    with log.with_suffix(".stderr").open("wb") as stderr:
        result = subprocess.run(["mix", *args], cwd=REPO, env=env, timeout=timeout,
                                stdout=subprocess.PIPE, stderr=stderr, check=False)
    log.write_bytes(result.stdout)
    return result.returncode


def qualify_model(endpoint, model, sampling, repetitions, directory):
    route = model["route"]
    directory.mkdir()
    qualify = directory / "qualify.json"
    trials = directory / "trials.ndjson"
    summary = directory / "summary.json"
    with tempfile.TemporaryDirectory(dir=directory) as scratch:
        wire = Path(scratch) / "wire.ndjson"
        oracle = Path(scratch) / "oracle.ndjson"
        wire.touch()
        oracle.touch()
        with relay(endpoint, route.split(":", 1)[1], sampling, repetitions, wire) as local:
            qualify_exit = mix(qualify, "exagent.qualify", "--model", route, "--json", "--yes",
                               "--base-url", local + "/qualify/v1", timeout=600)
            oracle_exit = mix(directory / "oracle.log", "run", str(PROBE), "run", route,
                              local, str(repetitions), str(oracle))
        # The relay has closed its handlers, so the classifier sees the complete journal.
        report_exit = mix(summary, "run", "--no-start", str(PROBE), "report",
                          str(repetitions), str(oracle), str(wire), str(trials))

    try:
        qualify_report = json.loads(qualify.read_text(encoding="utf-8"))
        qualify_status = qualify_report["status"]
    except (ValueError, KeyError):
        qualify_status = None
    oracle_summary = json.loads(summary.read_text(encoding="utf-8")) if report_exit == 0 else None
    return {**model, "artifact_directory": directory.name,
            "qualify": {"exit": qualify_exit, "status": qualify_status},
            "oracle_exit": oracle_exit, "report_exit": report_exit, "oracle": oracle_summary}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", action="store_true", required=True)
    parser.add_argument("--backend", choices=PROVIDERS, required=True)
    parser.add_argument("--endpoint", required=True)
    parser.add_argument("--plan", required=True, type=Path)
    parser.add_argument("--repetitions", type=int, default=100, help="stock trials per model per mode")
    parser.add_argument("--seed", type=int, default=44)
    parser.add_argument("--temperature", type=float, default=0.0)
    parser.add_argument("--artifacts", type=Path, required=True)
    args = parser.parse_args()
    if not (args.repetitions > 0 and 0 <= args.seed < 2**31 and 0 <= args.temperature <= 2):
        parser.error("require positive repetitions, a 31-bit nonnegative seed and temperature in [0, 2]")

    try:
        endpoint = Endpoint(args.endpoint, args.backend)
        plan = load_plan(args.plan, args.backend)
        args.artifacts = args.artifacts.resolve()
        args.artifacts.mkdir(mode=0o700)
        sampling = {"seed": args.seed, "temperature": args.temperature}
        if mix(args.artifacts / "compile.log", "compile", timeout=600):
            raise ValueError("Mix compilation failed; see compile logs")
        before = inventory(endpoint, args.backend, plan)
        manifest = {"version": 1, "endpoint": endpoint.url, "backend": args.backend,
                    "sampling": sampling, "repetitions_per_mode": args.repetitions,
                    "server": before, "plan": plan}
        write_json(args.artifacts / "manifest.json", manifest)
        results = []
        for index, model in enumerate(before["models"], 1):
            result = qualify_model(endpoint, model, sampling, args.repetitions,
                                   args.artifacts / f"model-{index:02d}")
            results.append(result)
            write_json(args.artifacts / "summary.json", {**manifest, "results": results})
        stable = True
        report = {**manifest, "results": results}
        if args.backend == "ollama":
            try:
                report["inventory_after"] = inventory(endpoint, args.backend, plan, preflight=False)
                stable = before == report["inventory_after"]
            except (KeyError, OSError, ValueError, http.client.HTTPException):
                report["inventory_after"] = None
                stable = False
        write_json(args.artifacts / "summary.json", report)
        print(args.artifacts / "summary.json")
        return int(not stable or any(
            not r["qualify"]["status"] or r["oracle_exit"] or r["report_exit"]
            or r["oracle"]["total"]["unobserved"] or r["oracle"]["total"]["oracle_missing"]
            for r in results
        ))
    except (KeyError, OSError, ValueError, http.client.HTTPException, subprocess.TimeoutExpired) as error:
        parser.exit(2, f"{parser.prog}: {error}\n")


if __name__ == "__main__":
    raise SystemExit(main())
