"""Wake and expire the real launcher's deadline after the receiver sees the POST."""
import os
from pathlib import Path
import runpy
import selectors
import signal
import time


def main():
    launcher = Path(__file__).resolve().parents[3] / "examples/otlp_transport/vm_launcher.py"
    launch = runpy.run_path(str(launcher))["main"]
    reader, writer = os.pipe2(os.O_NONBLOCK | os.O_CLOEXEC)
    expired = False

    def expire(_signum, _frame):
        nonlocal expired
        expired = True

    def deadline_clock():
        # Exceed any valid launch budget. The wait and reap guards use real time.
        return time.monotonic() + (10 if expired else 0)

    class Selector(selectors.DefaultSelector):
        def __init__(self):
            super().__init__()
            self.register(reader, selectors.EVENT_READ)

        def select(self, timeout=None):
            return [(key, mask) for key, mask in super().select(timeout) if key.fd != reader]

    signal.signal(signal.SIGUSR1, expire)
    previous_wakeup = signal.set_wakeup_fd(writer)
    try:
        launch(deadline_clock=deadline_clock, selector_factory=Selector)
    finally:
        signal.set_wakeup_fd(previous_wakeup)
        os.close(reader)
        os.close(writer)


if __name__ == "__main__":
    main()
