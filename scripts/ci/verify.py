"""Format, lint and run the tests the changes affect: `make verify`, the check between edits.

    verify.py <make> <since>

The tests are the ones `make pre-push` would pick (pre_push.gates), in the order that fails soonest,
and the first failure ends the run. Each step is one line with how long it took; its whole output
goes to a log, shown in part when the step fails. It covers what has changed since <since>, where
the branch left it: a branch behind origin/master isn't charged for what landed there.

It is not the gate. It names what it leaves to `make pre-push`, and neither records nor withdraws a
pass.
"""

from datetime import datetime
from pathlib import Path
import re
from statistics import median
import subprocess
import sys
import time

from pre_push import changed_paths, gate_env, gates, git

STEPS = ("app-lint", "vcs-lint", "app-package-test", "vcs-test", "app-test-gate")
# Ends the build half of app-test-gate. The halves are timed apart: one is the edit, the other the
# tests it selects.
BUILT = "** TEST BUILD SUCCEEDED **"
RESULT = re.compile(r"^Tests: |^\s+Summary \[")
# Worth seeing even when the step passes, and a wait as it happens: otherwise it looks like a hang.
WARNING = re.compile(r"^  (FLAKY|SLOW) ")
WAITING = re.compile(r"^gui-lock: ")
# A compiler's or a test's error, a Rust test's panic, and nextest's or test-summary.sh's failures.
ERROR = re.compile(r"(^|: )(fatal )?error(\[\w+\])?:|^thread '.*panicked at|^ +FAIL ")
KEPT_TIMES = 300


class Times:
    """How long each step took in this worktree, to say when one is much slower than it was."""

    def __init__(self, file):
        self.file = file
        self.rows = ([line.split("\t") for line in file.read_text().splitlines()]
                     if file.exists() else [])

    def usual(self, step):
        """The median of its last five passes, or None with fewer than three."""
        seconds = [float(row[1]) for row in self.rows if row[2] == step][-5:]
        return median(seconds) if len(seconds) > 2 else None

    def add(self, step, seconds):
        """Returns the time as text, with the usual one beside it when this is far above it."""
        usual = self.usual(step)
        self.rows.append([datetime.now().isoformat(timespec="seconds"), f"{seconds:.1f}", step])
        slow = usual is not None and seconds > usual * 1.5 + 5
        return f"{seconds:.0f}s" + (f" (usually {usual:.0f}s)" if slow else "")

    def save(self):
        self.file.write_text("".join("\t".join(row) + "\n" for row in self.rows[-KEPT_TIMES:]))


def run(make, args, log):
    """The exit code, the output's lines, and the seconds its build took if it says when that ended."""
    start, built, lines = time.monotonic(), None, []
    with log.open("w") as file, subprocess.Popen(
            [make, "--no-print-directory", *args], env=gate_env(), text=True, errors="replace",
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as process:
        for line in process.stdout:
            file.write(line)
            lines.append(line.rstrip("\n"))
            if WAITING.search(line):
                print(f"\n    {line.rstrip()}", end="", flush=True)
            if line.startswith(BUILT):
                built = time.monotonic() - start
    return process.returncode, lines, built


def explain(lines, log):
    """The first errors, each with the lines after it that say where or why, and how the output ended.
    A tool often repeats an error, which is shown once."""
    errors = {line: at for at, line in reversed(list(enumerate(lines))) if ERROR.search(line)}
    first = sorted(errors.values())[:20]
    shown = {at + after for at in first for after in range(4)}
    shown |= set(range(len(lines) - (8 if first else 40), len(lines)))
    before = -1
    for at in sorted(shown & set(range(len(lines)))):
        if at > before + 1:
            print("    ...")
        print(f"    {lines[at]}")
        before = at
    print(f"  The whole output: {log}")


def format_changed(make, paths, log):
    """Formats, and returns the exit code and the changed files it rewrote: an editor or agent that
    has one open holds the old text."""
    steps = [step for step, suffix, tree in (("app-format", ".swift", "macapp/"),
                                             ("vcs-format", ".rs", "vcs/"))
             if any(path.startswith(tree) and path.endswith(suffix) for path in paths)]
    files = [Path(path) for path in paths if path.endswith((".swift", ".rs")) and Path(path).is_file()]
    before = {file: file.read_bytes() for file in files}
    for step in steps:
        code, lines, _ = run(make, [step], log)
        if code:
            explain(lines, log)
            return code, []
    return 0, [str(file) for file in files if file.read_bytes() != before[file]]


def main(make, since):
    base = subprocess.run(["git", "merge-base", since, "HEAD"], text=True, capture_output=True)
    if base.returncode:
        print(f"verify: no commit in common with {since}. Name another: make verify SINCE=<commit>")
        return 1
    paths = changed_paths(since=base.stdout.strip())
    if not paths:
        print(f"verify: nothing has changed since {since}")
        return 0
    planned = {args[0]: args for args in gates(paths)}
    later = [name for name in planned if name not in STEPS]
    logs = Path(git("rev-parse", "--git-path", "verify"))
    logs.mkdir(exist_ok=True)
    times = Times(logs / "times.tsv")
    start = time.monotonic()
    print(f"verify: {len(paths)} changed file{'s' * (len(paths) != 1)} since {since}", flush=True)

    code, rewritten = format_changed(make, paths, logs / "format.log")
    for file in rewritten:
        print(f"  reformatted {file}")
    failed = "format" if code else None
    steps = [name for name in STEPS if name in planned]
    while steps and not failed:
        name = steps.pop(0)
        print(f"  {name:17}", end="", flush=True)
        log = logs / f"{name}.log"
        began = time.monotonic()
        code, lines, built = run(make, planned[name], log)
        took = time.monotonic() - began
        if code:
            failed = name
            print(f"FAILED after {took:.0f}s")
            explain(lines, log)
            continue
        # The arguments are part of a step's name: they say which tests it ran.
        step = " ".join(planned[name])
        spent = times.add(step, took) if built is None else (
            f"build {times.add('build', built)}, tests {times.add(step, took - built)}")
        print("  ".join([spent, *(line.strip() for line in lines if RESULT.search(line))]))
        for line in filter(WARNING.search, lines):
            print(f"  {line}")
    times.save()

    if failed:
        rest = f" Not run: {', '.join(steps)}." if steps else ""
        print(f"verify: FAILED: {failed}.{rest}")
        return 1
    print(f"verify: passed in {time.monotonic() - start:.0f}s. Left to make pre-push: "
          f"{', '.join(later)}")
    return 0


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:]))
