#!/usr/bin/env python3
"""Prints one shard's xcodebuild test selection for nightly-uitests.yml.

The UI suite outgrew one hosted runner's job (two hours, and the build takes the first twelve
minutes), so the workflow runs it as a matrix and each job runs every shards-th test class.

Usage: uitest_shard.py <shard> <shards> [FLAG ...]
  shard/shards  this job's share, 1-based, and how many jobs split the run
  FLAG ...      the run's xcodebuild selection: make's APP_UITEST_FLAGS, or a dispatch's own

With -only-testing: entries among the flags, those are what the shards divide, by class, as
macapp/Scripts/uitest-vm.sh splits them. Without, or with the target alone among them (the whole
suite), every test class the UI-test target declares, less a class a -skip-testing: entry skips whole. Every other flag reaches every shard. Prints
nothing when the shard has no class to run, which the workflow takes as nothing to do.

A class's tests stay in one shard: they share its setUp and its fixture, and a test id an
-only-testing: entry names may be a class or one of its tests.
"""

import re
import sys
from pathlib import Path

TARGET = "WorkroomAppUITests"
SOURCES = Path(__file__).resolve().parents[2] / "macapp" / TARGET
DECLARATION = re.compile(r"^\s*(?:final\s+)?class\s+(\w+)\s*:\s*XCTestCase\b", re.M)


def declared_classes(sources=SOURCES):
    """Every XCTestCase subclass the UI-test target's Swift files declare."""
    return {name for path in sources.glob("*.swift") for name in DECLARATION.findall(path.read_text())}


def class_of(test_id):
    """The class a test id names: `Target/Class` or `Target/Class/test` gives `Class`."""
    parts = test_id.split("/")
    return parts[1] if len(parts) > 1 and parts[0] == TARGET else parts[0]


def shard_flags(shard, shards, flags, classes):
    """This shard's flags: the shared ones, then the -only-testing: entries of its classes."""
    if not 1 <= shard <= shards:
        raise ValueError(f"shard {shard} is not between 1 and {shards}")
    only = [f.split(":", 1)[1] for f in flags if f.startswith("-only-testing:")]
    rest = [f for f in flags if not f.startswith("-only-testing:")]
    # The target alone (`-only-testing:WorkroomAppUITests`, the workflow's whole-suite dispatch)
    # selects every class, so it is shared out as if no class were named.
    if TARGET in only:
        only = []
    if only:
        names = sorted({class_of(t) for t in only})
        mine = set(names[shard - 1 :: shards])
        picked = [t for t in only if class_of(t) in mine]
    else:
        skipped = {
            class_of(f.split(":", 1)[1])
            for f in rest
            if f.startswith("-skip-testing:") and len(f.split(":", 1)[1].split("/")) <= 2
        }
        picked = [f"{TARGET}/{name}" for name in sorted(classes - skipped)[shard - 1 :: shards]]
    if not picked:
        return []
    return rest + [f"-only-testing:{t}" for t in picked]


def main(argv):
    if len(argv) < 2:
        sys.exit(__doc__.strip().split("\n\n")[1])
    shard, shards = int(argv[0]), int(argv[1])
    flags = [f for arg in argv[2:] for f in arg.split()]
    print(" ".join(shard_flags(shard, shards, flags, declared_classes())))


if __name__ == "__main__":
    main(sys.argv[1:])
