"""Delete old UI-test results and stale Cargo output, which nothing else ever removes.

    prune_build_caches.py [--daily] [--dry-run]

Covers every checkout `git worktree list` names, and the Linux lint cache they share:

- `macapp/DerivedData/Logs/TestVM/<run>/`, which uitest-vm.sh makes for each `make app-uitest-vm`:
  all but the newest KEEP_RUNS, once a day old. These can't be made again. Renaming a run, or adding
  any file to it, keeps it.
- Cargo's build units and incremental sessions in `vcs/target`, once nothing in one has been written
  for MAX_AGE_DAYS, or OWN_MAX_AGE_DAYS for the workspace's own crates. Cargo keeps every superseded
  one, and the daily edits are to our own: one checkout held 543 of `workroom`'s (2027-01-01). One
  that is still wanted is rebuilt, with what depends on it: macOS doesn't keep access times current,
  so "last written" is the only age there is.
- `target-<checkout>` in vcs/scripts/lint-linux.sh's cache, whole, after as long without a write.
  Every checkout gets one, and a deleted workroom leaves its behind.

What proves a folder is theirs to delete:

- No symlink is followed below a checkout or the cache folder (`folders`, `remove`). Markers, locks
  and the stamp must be regular files, opened without following a link or waiting on a FIFO.
- A run has the runner's exact name for it, holds nothing but what the runner and its guests write,
  and the runner, whose pid is in the name, is gone.
- Cargo output is in a folder with Cargo's own CACHEDIR.TAG, and has the name and the contents Cargo
  gives it. The profile's locks are held, then no cargo or rustc may be running: a test runner starts
  binaries after its cargo let go of them. A cargo that starts later waits, and rebuilds what went.
- A lint target has that tag too, and no process names it, checked just before each one goes. (Docker
  Desktop's bind mount doesn't make flock exclusive, so its locks prove nothing.)

A folder that fails any of these is left alone, and the rest are still pruned.

--daily is for the make targets that run this first: it does nothing in CI or when the last complete
prune is under a day old, prints only what it freed, and never fails the run. --dry-run deletes
nothing and says what would go.
"""

import argparse
import contextlib
import errno
import fcntl
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import time


ROOT = Path(__file__).resolve().parents[2]
DAY = 86400
KEEP_RUNS = 10
MAX_AGE_DAYS = 7
OWN_MAX_AGE_DAYS = 2

RUN = re.compile(r"\d{4}\.\d\d\.\d\d_\d\d-\d\d-\d\d-(\d+)")
RUN_ENTRY = re.compile(
    r"products\.tar|(UITests|merged|shard-\d+)\.xcresult|wr-uitest-\d+-\d+\.(tart\.log|tests\.json)")
PACKAGE = re.compile(r'^\[package\][^\[]*?^name = "([^"]+)"', re.M)
UNIT = re.compile(r"[0-9a-f]{16}")
UNIT_ENTRY = re.compile(r"fingerprint|out|run")
INCREMENTAL = re.compile(r"\w+-[0-9a-z]{13}")
SESSION = re.compile(r"s-.+")
LINT_TARGET = re.compile(r"target-[0-9a-f]{12}")
CARGO_TAG = (b"Signature: 8a477f597d28d172789f06886806bc55\n", b"created by cargo")
CARGO_LOCKS = (".cargo-lock", ".cargo-build-lock", ".cargo-artifact-lock")
CARGO_PROCESSES = {"cargo", "cargo-nextest", "cargo-zigbuild", "rustc", "rustdoc", "clippy-driver"}


def real(path):
    """Whether no part of `path` is a symlink. The roots every path here starts from are resolved."""
    return os.path.realpath(path) == str(path)


def folders(path):
    """The real folders in `path`, never through a symlink; none when it can't be read."""
    if not real(path):
        return []
    try:
        with os.scandir(path) as entries:
            return [Path(e.path) for e in entries if e.is_dir(follow_symlinks=False)]
    except OSError:
        return []


def files(path):
    """The lstat of everything under `path` that isn't a folder."""
    for folder, _, names in os.walk(path):
        for name in names:
            with contextlib.suppress(FileNotFoundError):
                yield os.lstat(os.path.join(folder, name))


def holds_only(path, entry):
    """Whether `path` has something in it and every name there matches `entry`."""
    names = os.listdir(path)
    return bool(names) and all(entry.fullmatch(name) for name in names)


def idle_since(path, cutoff):
    """Whether `path` and everything in it was last written before `cutoff`."""
    return path.lstat().st_mtime < cutoff and all(f.st_mtime < cutoff for f in files(path))


def open_regular(path, flags=os.O_RDONLY):
    """A descriptor for the regular file `path`: an OSError for a link, a FIFO or a folder."""
    fd = os.open(path, flags | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        os.close(fd)
        raise OSError(errno.EINVAL, "not a regular file", str(path))
    return fd


def cargo_made(folder):
    """Whether `folder` has the cache tag Cargo writes in its target folders."""
    try:
        with open(open_regular(folder / "CACHEDIR.TAG"), "rb") as tag:
            text = tag.read(4096)
    except OSError:
        return False
    return text.startswith(CARGO_TAG[0]) and CARGO_TAG[1] in text


def pid_alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except (PermissionError, OverflowError):
        pass
    return True


def processes():
    """Every process's command line."""
    return subprocess.run(["ps", "-axo", "command="], check=True, capture_output=True,
                          text=True, errors="replace").stdout.splitlines()


def checkouts(root):
    # Not a hook's GIT_DIR, which would name another repository.
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    out = subprocess.run(["git", "-C", str(root), "worktree", "list", "--porcelain", "-z"],
                         check=True, capture_output=True, env=env).stdout
    return [Path(os.fsdecode(f[len(b"worktree "):])) for f in out.split(b"\0")
            if f.startswith(b"worktree ")]


def old_runs(logs, now):
    """The TestVM runs of `logs` to delete."""
    runs = sorted((d for d in folders(logs) if RUN.fullmatch(d.name)), key=lambda d: d.name)
    for run in runs[:-KEEP_RUNS]:
        if (not pid_alive(int(RUN.fullmatch(run.name)[1])) and run.lstat().st_mtime < now - DAY
                and holds_only(run, RUN_ENTRY)):
            yield run


def cargo_profiles(target):
    """The profile folders of a Cargo target folder, those of target folders inside it included."""
    pending = [target]
    while pending:
        folder = pending.pop()
        if real(folder) and cargo_made(folder):
            for child in folders(folder):
                if os.path.lexists(child / CARGO_LOCKS[0]):
                    yield child
                else:
                    pending.append(child)


def own_packages(workspace):
    """The names of the packages in a Cargo workspace's `crates`. One whose manifest isn't a regular
    file there is left out, so its units keep the longer limit."""
    names = set()
    for crate in folders(workspace / "crates"):
        with contextlib.suppress(OSError):
            with open(open_regular(crate / "Cargo.toml"), encoding="utf-8", errors="replace") as file:
                names.update(PACKAGE.findall(file.read()))
    return names


def stale_units(profile, own, cutoff, own_cutoff):
    """The build units and incremental sessions to delete in a profile: those of the packages `own`
    last written before `own_cutoff`, and the rest before `cutoff`. Cargo compiles only a workspace's
    own crates incrementally, so every session is one of those. What a Cargo before 1.100 left
    (`deps`, `.fingerprint`, `build/<package>-<hash>`) stays: it can't be judged unit by unit."""
    units = [(d, SESSION, own_cutoff) for d in folders(profile / "incremental")
             if INCREMENTAL.fullmatch(d.name)]
    units += [(d, UNIT_ENTRY, own_cutoff if package.name in own else cutoff)
              for package in folders(profile / "build") for d in folders(package)
              if UNIT.fullmatch(d.name)]
    for unit, entry, cutoff in units:
        if holds_only(unit, entry) and idle_since(unit, cutoff):
            yield unit


@contextlib.contextmanager
def cargo_locks(profile):
    """Holds a profile's Cargo locks. A BlockingIOError when a cargo has one, and another OSError
    when one isn't a lock file Cargo made."""
    with contextlib.ExitStack() as opened:
        for name in CARGO_LOCKS:
            try:
                fd = open_regular(profile / name)
            except FileNotFoundError:
                continue
            opened.callback(os.close, fd)
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield


def remove(path):
    if not real(path):
        raise OSError(errno.ELOOP, "now behind a symlink", str(path))
    # First, so a delete cut short never leaves a fingerprint that vouches for output that's gone:
    # Cargo then fails every build that needs a build script's.
    if path / "fingerprint" in folders(path):
        shutil.rmtree(path / "fingerprint")
    shutil.rmtree(path)


class Pruner:
    def __init__(self, dry_run=False, quiet=False, now=None, processes=processes):
        self.dry_run = dry_run
        self.quiet = quiet
        self.now = now or time.time()
        self.processes = processes
        self.cutoff = self.now - MAX_AGE_DAYS * DAY
        self.own_cutoff = self.now - OWN_MAX_AGE_DAYS * DAY
        self.freed = 0
        self.complete = True

    def say(self, text):
        if not self.quiet:
            print(text, flush=True)

    def delete(self, paths, what):
        """Deletes `paths`, and reports how many `what` went and the space they held."""
        count = size = 0
        for path in paths:
            # A file with another name (cargo links its binaries into the profile) frees nothing.
            held = sum(f.st_blocks * 512 for f in files(path)
                       if f.st_nlink == 1 and stat.S_ISREG(f.st_mode))
            if not self.dry_run:
                try:
                    remove(path)
                except OSError as error:
                    self.complete = False
                    print(f"prune-caches: could not delete {path}: {error}", file=sys.stderr)
                    continue
            count += 1
            size += held
        if count:
            self.freed += size
            self.say(f"{size / 1e9:8.1f} GB  {count} {what}")

    def cargo(self, workspace):
        own = own_packages(workspace)
        for profile in cargo_profiles(workspace / "target"):
            try:
                with cargo_locks(profile):
                    # Under the locks: a runner that got its binaries before them shows up here.
                    if any(os.path.basename(c.split(" ", 1)[0]) in CARGO_PROCESSES
                           for c in self.processes()):
                        raise BlockingIOError
                    self.delete(stale_units(profile, own, self.cutoff, self.own_cutoff),
                                f"Cargo folders in {profile}")
            except BlockingIOError:
                self.complete = False
                self.say(f"             left {profile}: a cargo is running")
            except OSError as error:
                self.say(f"             left {profile}: {error}")

    def stale_lint_targets(self, cache):
        for arch in folders(cache):
            for target in folders(arch):
                if (LINT_TARGET.fullmatch(target.name) and cargo_made(target)
                        and idle_since(target, self.cutoff)
                        # The launcher builds its image before any argument names the target.
                        and not any(target.name in c or "lint-linux.sh" in c
                                    for c in self.processes())):
                    yield target

    def run(self, roots, caches):
        for root in map(Path, map(os.path.realpath, roots)):
            logs = root / "macapp/DerivedData/Logs/TestVM"
            self.delete(old_runs(logs, self.now), f"UI-test runs in {logs}")
            self.cargo(root / "vcs")
        lint = Path(os.path.realpath(caches)) / "linux-lint"
        self.delete(self.stale_lint_targets(lint), f"Linux lint targets in {lint}")


def main(argv=None):
    parser = argparse.ArgumentParser(description="Delete old UI-test results and stale Cargo output.")
    parser.add_argument("--daily", action="store_true")
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args(argv)
    if args.daily and os.environ.get("CI"):
        return
    caches = Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache") / "workroom"
    caches.mkdir(parents=True, exist_ok=True)
    # Its lock keeps two prunes apart; its contents are when the last complete one ended.
    with open(open_regular(caches / "prune-build-caches.stamp", os.O_RDWR | os.O_CREAT), "r+") as stamp:
        try:
            fcntl.flock(stamp, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            if not args.daily:
                print("prune-caches: another prune is running")
            return
        last = stamp.read().strip()
        if args.daily and last.isdigit() and 0 <= time.time() - int(last) < DAY:
            return
        pruner = Pruner(dry_run=args.dry_run, quiet=args.daily)
        pruner.run(checkouts(ROOT), caches)
        if pruner.complete and not args.dry_run:
            stamp.seek(0)
            stamp.truncate()
            stamp.write(str(int(time.time())))
    if pruner.freed or not args.daily:
        verb = "would free" if args.dry_run else "freed"
        print(f"prune-caches: {verb} about {pruner.freed / 1e9:.1f} GB of old build output")


if __name__ == "__main__":
    try:
        main()
    except (OSError, subprocess.SubprocessError) as error:
        print(f"prune-caches: {error}", file=sys.stderr)
        # Housekeeping never fails the make target it runs before.
        sys.exit(0 if "--daily" in sys.argv else 1)
