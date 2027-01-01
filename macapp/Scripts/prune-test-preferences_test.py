#!/usr/bin/env python3
"""Tests for prune-test-preferences.py, in throwaway directories only.

Run: python3 macapp/Scripts/prune-test-preferences_test.py
"""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).with_name("prune-test-preferences.py")
BASE = "com.developwithstyle.workroom.tests"


def ended_pid():
    process = subprocess.Popen(["/usr/bin/true"])
    process.wait()
    return process.pid


class PruneTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.directory = self.root / "Preferences"
        self.directory.mkdir()
        self.dead = ended_pid()

    def add(self, name):
        path = self.directory / name
        path.write_text("settings")
        return path

    def run_script(self, *args, directory=None):
        # A timeout, so opening a FIFO fails the test rather than hanging it.
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "--directory", str(directory or self.directory), *args],
            capture_output=True, text=True, timeout=20)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result

    def names(self):
        return sorted(path.name for path in self.directory.iterdir())

    def test_deletes_an_ended_hosts_file_and_keeps_a_running_ones(self):
        self.add(f"{BASE}.{self.dead}.plist")
        mine = self.add(f"{BASE}.{os.getpid()}.plist")
        # launchd: a process this user may not signal is a process all the same.
        other_users = self.add(f"{BASE}.1.plist")
        result = self.run_script()
        self.assertEqual(self.names(), sorted([mine.name, other_users.name]))
        self.assertIn("Deleted 1 preference file(s)", result.stdout)
        self.assertEqual(self.run_script().stdout, "")

    def test_keeps_every_name_that_is_not_exactly_a_hosts(self):
        kept = [
            f"{BASE}.plist", "com.developwithstyle.workroom.plist",
            "com.developwithstyle.workroom.dev.plist",
            f"com.developwithstyle.workroom.dev.{self.dead}.plist",
            f"{BASE}.{self.dead}", f"{BASE}.{self.dead}.plist.bak", f"{BASE}.{self.dead}.plist\n",
            f"{BASE}.{self.dead}.extra.plist", f"{BASE}.-{self.dead}.plist",
            f"{BASE}.0.plist", f"{BASE}.0{self.dead}.plist", f"{BASE}.x{self.dead}.plist",
            f"{BASE}.99999999999999999999.plist", f"{BASE}.٣٣٣٣٣.plist",
            f"x{BASE}.{self.dead}.plist", f"{BASE.replace('.', '-')}.{self.dead}.plist",
        ]
        for name in kept:
            self.add(name)
        before = self.names()
        self.run_script()
        self.assertEqual(self.names(), before)

    def test_keeps_links_fifos_and_directories_without_opening_or_following_them(self):
        target = self.root / "real.plist"
        target.write_text("keep")
        linked = self.root / "linked.plist"
        linked.write_text("keep")
        pids = []
        while len(pids) < 5:
            pid = ended_pid()
            if pid not in pids:
                pids.append(pid)
        paths = [self.directory / f"{BASE}.{pid}.plist" for pid in pids]
        paths[0].symlink_to(target)
        paths[1].symlink_to(self.root / "missing")
        os.link(linked, paths[2])
        os.mkfifo(paths[3])
        paths[4].mkdir()
        before = self.names()
        result = self.run_script()
        self.assertEqual(self.names(), before)
        self.assertEqual((target.read_text(), linked.read_text()), ("keep", "keep"))
        self.assertEqual((result.stdout, result.stderr), ("", ""))

    def test_a_dry_run_names_the_files_and_deletes_none(self):
        name = self.add(f"{BASE}.{self.dead}.plist").name
        self.assertEqual(self.run_script("--dry-run").stdout, f"would delete {name}\n")
        self.assertEqual(self.names(), [name])

    def test_a_folder_it_cannot_use_never_fails_the_run(self):
        self.assertIn("couldn't read", self.run_script(directory=self.root / "none").stderr)
        name = self.add(f"{BASE}.{self.dead}.plist").name
        self.directory.chmod(0o500)
        self.addCleanup(self.directory.chmod, 0o700)
        result = self.run_script()
        self.assertIn(f"couldn't delete {name}", result.stderr)
        self.assertEqual(result.stdout, "")


if __name__ == "__main__":
    unittest.main()
