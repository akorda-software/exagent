"""Forward terminal Ctrl-C to a signal the BEAM can trap on POSIX."""

import signal
import subprocess
import sys


def main():
    child = None
    interrupted = False

    def forward_interrupt(_signal, _frame):
        nonlocal interrupted
        interrupted = True
        if child is not None:
            child.send_signal(signal.SIGUSR2)

    signal.signal(signal.SIGINT, forward_interrupt)
    command = ["mix", "run", "examples/cancellable_batch.exs", *sys.argv[1:]]
    child = subprocess.Popen(command, start_new_session=True)
    if interrupted:
        child.send_signal(signal.SIGUSR2)

    status = child.wait()
    if interrupted and status == -signal.SIGUSR2:
        return 130  # Interrupt arrived before Mix installed the handler.
    return status if status >= 0 else 128 - status


if __name__ == "__main__":
    sys.exit(main())
