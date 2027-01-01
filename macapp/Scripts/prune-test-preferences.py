#!/usr/bin/env python3
"""Delete the preference files earlier unit test runs left in ~/Library/Preferences.

    prune-test-preferences.py [--dry-run] [--directory DIR]

Each unit test host keeps its preferences in a domain of its own, named for its pid
(`UserDefaults.app`, DefaultsSuite.swift), so every run leaves one file per worker. `make app-test`
runs this once before its hosts start. The hosts used to do it themselves with
`removePersistentDomain`, which empties a file but leaves it there: after two months each of 18
hosts was clearing 13,602 of them at launch, one request to cfprefsd at a time, for about 20s.

What makes a file ours to delete, every part of it required:

- its name is exactly `com.developwithstyle.workroom.tests.<pid>.plist`. Only a Debug build under
  XCTest writes that name. The XCUITest suite (no pid) and every app's own preferences don't match.
- no process has that pid. One that does may be a host running now, in this workroom or another, so
  any answer but "no such process" keeps the file. A pid since reused by some other program keeps it
  too, until that program ends.
- it is a regular file with one link, owned by this user, looked at without following a link or
  opening it, so a symlink, a FIFO or a hard link to something else is left alone.

cfprefsd may still hold a deleted file's values. Nothing reads them: a host whose pid was used before
clears its domain before its first read. Should cfprefsd write one out again, the next run deletes it.

Prints what it deleted, and nothing when there was nothing to do. A file it can't delete is reported
and passed over, so housekeeping never fails a test run.
"""

import argparse
import os
import re
import stat
import sys

NAME = re.compile(r"com\.developwithstyle\.workroom\.tests\.([1-9][0-9]{0,8})\.plist", re.ASCII)


def is_gone(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    except OSError:
        pass
    return False


def prune(directory, dry_run):
    """Deletes what qualifies in `directory` and returns how many files that was."""
    count = 0
    folder = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
    try:
        for name in sorted(os.listdir(folder)):
            match = NAME.fullmatch(name)
            if not match:
                continue
            try:
                info = os.stat(name, dir_fd=folder, follow_symlinks=False)
                ours = (stat.S_ISREG(info.st_mode) and info.st_nlink == 1
                        and info.st_uid == os.getuid())
                # The pid last, so nothing but the delete comes between the answer and its use.
                if not ours or not is_gone(int(match[1])):
                    continue
                if dry_run:
                    print(f"would delete {name}")
                else:
                    os.unlink(name, dir_fd=folder)
                count += 1
            except FileNotFoundError:
                continue  # Another workroom's run deleted it first.
            except OSError as error:
                print(f"prune-test-preferences: couldn't delete {name}: {error.strerror}",
                      file=sys.stderr)
    finally:
        os.close(folder)
    return count


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--dry-run", action="store_true", help="print what would go, delete nothing")
    parser.add_argument("--directory", default=os.path.expanduser("~/Library/Preferences"),
                        help="look here instead (for the tests)")
    options = parser.parse_args()
    try:
        count = prune(options.directory, options.dry_run)
    except OSError as error:
        print(f"prune-test-preferences: couldn't read {options.directory}: {error.strerror}",
              file=sys.stderr)
        return
    if count and not options.dry_run:
        print(f"Deleted {count} preference file(s) left by earlier unit test runs")


if __name__ == "__main__":
    main()
