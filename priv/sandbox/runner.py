"""Trusted guest entrypoint for ExAgent's Docker adapter."""

import base64
import ctypes
import json
import os
import select
import signal
import stat
import subprocess
import sys
import time


def output(process, limit, deadline):
    data = bytearray()
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([process.stdout], [], [], remaining)[0]:
            return "timed_out", None, data

        chunk = os.read(process.stdout.fileno(), min(8192, limit + 1 - len(data)))
        if not chunk:
            try:
                code = process.wait(timeout=max(0, deadline - time.monotonic()))
            except subprocess.TimeoutExpired:
                return "timed_out", None, data
            return "exited", code if code >= 0 else 128 - code, data

        data.extend(chunk)
        if len(data) > limit:
            return "output_limit", None, data[:limit]


def capture(limit):
    try:
        fd = os.open("/tmp/capture.png", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "rb") as image:
            info = os.fstat(image.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_size > limit:
                return None
            data = image.read(limit + 1)
    except OSError:
        return None
    return encoded(data) if len(data) <= limit else None


def encoded(data):
    return base64.b64encode(data).decode("ascii")


def main():
    time_ms, output_limit, capture_limit = map(int, sys.argv[1:])
    # A same-UID child must not be able to use the wrapper's stdout as its own.
    if ctypes.CDLL(None).prctl(4, 0, 0, 0, 0) != 0:  # PR_SET_DUMPABLE
        raise SystemExit(1)

    deadline = time.monotonic() + time_ms / 1000
    process = subprocess.Popen(
        [sys.executable, "-I", "-B", "/exagent/program.py"],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        start_new_session=True,
    )
    try:
        status, code, data = output(process, output_limit, deadline)
    finally:
        # The process group is private. The container's PID namespace also
        # kills any descendants that changed groups when this entrypoint exits.
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        process.stdout.close()

    print(json.dumps({
        "status": status,
        "exit_code": code,
        "output": encoded(data),
        "truncated": status == "output_limit",
        "capture": capture(capture_limit),
    }))


if __name__ == "__main__":
    main()
