#!/usr/bin/env python3
"""Give a new worktree the Swift packages the main checkout already has.

    seed-swift-packages.py [<checkout>]     (default: the checkout holding this script)

A worktree's first build fetched every remote package from SwiftPM's cache and unpacked Sentry's and
Sparkle's frameworks again: about 25s of it, before anything compiled (measured 2027-01-02). `make`
runs this before the builds. It does nothing once DerivedData/SourcePackages is there, or in the main
checkout.

What it copies is the repositories and the unpacked frameworks, as APFS clones, which take no space
until one side changes. What it leaves out is the checkouts: each names the repository it borrows
objects from by full path, so a copied one breaks when the main checkout's packages are cleaned.
SwiftPM makes them again from the copied repositories in about 2s. The list of what is there
(workspace-state.json) holds full paths too, and is rewritten for this worktree, so nothing here
depends on the main checkout afterwards.

SwiftPM still checks every pin against this worktree's own Package.resolved, and fetches whatever the
copy doesn't have. So whenever anything is unusual this copies nothing, and the build downloads as it
always did: the list changing during the copy (the main checkout is resolving), another disk (a copy
there would take gigabytes), or a file it can't read. It never fails the build.
"""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

PARTS = ("repositories", "artifacts", "prebuilts")
STATE = "workspace-state.json"
# The layout this was written against (Xcode 27.3). Another may hold paths somewhere else.
STATE_VERSION = 7


def main_checkout(checkout):
    listed = subprocess.run(["git", "worktree", "list", "--porcelain", "-z"], cwd=checkout,
                            check=True, capture_output=True).stdout
    return Path(os.fsdecode(listed.split(b"\0")[0].removeprefix(b"worktree "))).resolve()


def moved(value, old, new):
    """`value` with every path under `old` now under `new`."""
    if isinstance(value, dict):
        return {key: moved(item, old, new) for key, item in value.items()}
    if isinstance(value, list):
        return [moved(item, old, new) for item in value]
    if isinstance(value, str) and value.startswith(f"{old}/"):
        return f"{new}{value[len(str(old)):]}"
    return value


def seed(checkout):
    """What it did, or None when there was nothing to do."""
    packages = checkout / "macapp/DerivedData/SourcePackages"
    if os.path.lexists(packages):
        return None
    main = main_checkout(checkout)
    donor = main / "macapp/DerivedData/SourcePackages"
    if main == checkout or not (donor / STATE).is_file():
        return None
    packages.parent.mkdir(parents=True, exist_ok=True)
    if donor.stat().st_dev != packages.parent.stat().st_dev:
        return None
    before = (donor / STATE).read_bytes()
    state = json.loads(before)
    if state["version"] != STATE_VERSION:
        raise ValueError(f"its list is version {state['version']}, not {STATE_VERSION}")
    # Beside its destination, for the rename. Only this run's own folder is ever removed.
    staged = Path(tempfile.mkdtemp(dir=packages.parent, prefix=".SourcePackages-"))
    try:
        for part in PARTS:
            if (donor / part).is_dir():
                subprocess.run(["/bin/cp", "-Rc", donor / part, staged / part], check=True,
                               capture_output=True, text=True)
        if (donor / STATE).read_bytes() != before:
            raise ValueError("it changed during the copy")
        (staged / STATE).write_text(json.dumps(moved(state, main, checkout), indent=2))
        staged.chmod(0o755)
        staged.rename(packages)
    except BaseException:
        shutil.rmtree(staged, ignore_errors=True)
        raise
    return f"Copied the Swift packages from {main}"


def main(checkout):
    try:
        done = seed(checkout)
    except subprocess.CalledProcessError as error:
        done = f"Not copying the main checkout's Swift packages: {(error.stderr or error)!s:.300}"
    except (OSError, ValueError, KeyError, TypeError) as error:
        done = f"Not copying the main checkout's Swift packages: {error}"
    if done:
        print(done.strip(), flush=True)


if __name__ == "__main__":
    main(Path(sys.argv[1] if len(sys.argv) > 1 else Path(__file__).parents[2]).resolve())
