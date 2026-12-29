#!/usr/bin/env python3
"""Runs a UI-test command and stops it once XCTest can no longer launch the app.

A hosted macOS runner sometimes gets into a state where the app starts but XCTest never learns its
process ID, or hangs before launching it. No later test recovers, and each takes up to its 10-minute
allowance to fail, so the job runs to its time limit. The run ends here instead, as a failure: at the
first missing process ID, or the second test in a row to use up its allowance (one may just be slow).

Usage: uitest_stop_on_stall.py <command> [ARG ...]
"""

import os
import signal
import subprocess
import sys
import threading

NO_PROCESS = b"does not have a process ID"
TIMED_OUT = b"exceeded execution time allowance"
PASSED = b"]' passed ("


def signal_group(process, sig):
    try:
        os.killpg(process.pid, sig)
    except ProcessLookupError:
        pass


def run(command, out=sys.stdout.buffer, grace=120):
    """Runs `command`, copying its output to `out`. Returns its exit status, or 1 if it stalled.

    A stalled command is interrupted, so xcodebuild can write its result bundle, and killed after
    `grace` seconds.
    """
    # Its own process group, so make, its shells and xcodebuild are all stopped.
    process = subprocess.Popen(
        command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True
    )
    killer = None
    timeouts = 0
    for line in process.stdout:
        out.write(line)
        out.flush()
        if TIMED_OUT in line:
            timeouts += 1
        elif PASSED in line:
            timeouts = 0
        if killer is None and (NO_PROCESS in line or timeouts == 2):
            out.write(
                b"::error::XCTest can no longer launch the app on this runner. Stopped the shard;"
                b" its remaining tests did not run.\n"
            )
            out.flush()
            killer = threading.Timer(grace, signal_group, (process, signal.SIGKILL))
            killer.start()
            signal_group(process, signal.SIGINT)
    process.stdout.close()
    status = process.wait()
    if killer is None:
        return status if status >= 0 else 128 - status
    killer.cancel()
    return 1


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    sys.exit(run(sys.argv[1:]))
