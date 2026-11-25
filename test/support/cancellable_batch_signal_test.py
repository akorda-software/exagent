"""Exercise the documented Mix launcher through a real terminal."""

import errno
import json
import os
from pathlib import Path
import pty
import select
import signal
import subprocess
import sys
import tempfile
import time


ROOT = Path(__file__).resolve().parents[2]


def collect(terminal, transcript, until, deadline):
    while until is None or until not in transcript:
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([terminal], [], [], remaining)[0]:
            raise AssertionError(transcript.decode(errors="replace"))

        try:
            chunk = os.read(terminal, 4096)
        except OSError as error:
            if error.errno != errno.EIO:
                raise
            chunk = b""

        if not chunk:
            assert until is None, transcript
            break
        transcript += chunk

    return transcript


def interrupt(command):
    pid, terminal = pty.fork()
    if pid == 0:
        os.chdir(ROOT)
        os.execv(sys.executable, command)

    status = None
    try:
        deadline = time.monotonic() + 40
        transcript = collect(terminal, b"", b"second waiting for model", deadline)
        assert b"first accepted" in transcript, transcript
        os.write(terminal, b"\x03")
        transcript = collect(terminal, transcript, None, deadline)
        _, status = os.waitpid(pid, 0)
        assert os.waitstatus_to_exitcode(status) == 130, transcript
        assert b"Batch cancelled." in transcript, transcript
    finally:
        if status is None:
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            os.waitpid(pid, 0)
        os.close(terminal)


def main():
    assert os.environ.get("EXAGENT_OFFLINE") == "1"
    with tempfile.TemporaryDirectory(prefix="exagent-cli-") as directory:
        path = Path(directory) / "batch.json"
        path.write_text("previous batch", encoding="utf-8")
        launcher = ROOT / "examples" / "cancellable_batch.py"
        command = [sys.executable, str(launcher), "--output", str(path)]

        interrupt(command + ["--stall", "--timeout", "10000"])
        assert path.read_text(encoding="utf-8") == "previous batch"
        assert list(Path(directory).iterdir()) == [path]
        print("PTY Ctrl-C: exit 130 during the second run, previous batch intact")

        timed_out = subprocess.run(
            command + ["--stall", "--timeout", "3000"],
            cwd=ROOT, capture_output=True, text=True, timeout=40
        )
        assert timed_out.returncode == 124, timed_out.stdout + timed_out.stderr
        assert "first accepted" in timed_out.stdout
        assert "second waiting for model" in timed_out.stdout
        assert path.read_text(encoding="utf-8") == "previous batch"
        assert list(Path(directory).iterdir()) == [path]
        print("Batch deadline: exit 124 during the second run, previous batch intact")

        success = subprocess.run(command, cwd=ROOT, capture_output=True, text=True, timeout=40)
        assert success.returncode == 0, success.stdout + success.stderr
        assert json.loads(path.read_text(encoding="utf-8")) == [
            {"id": "first", "output": "Answer for first."},
            {"id": "second", "output": "Answer for second."},
        ]
        assert list(Path(directory).iterdir()) == [path]
        print("Batch success: exit 0 after publishing both accepted results")


if __name__ == "__main__":
    main()
