#!/usr/bin/env python3
"""Tests for seed-swift-packages.py, in throwaway repositories only.

Run: python3 macapp/Scripts/seed-swift-packages_test.py
"""

import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).with_name("seed-swift-packages.py")
PACKAGES = "macapp/DerivedData/SourcePackages"


def git(cwd, *args):
    subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@example.org",
                    "-c", "commit.gpgsign=false", *args], cwd=cwd, check=True, capture_output=True)


class SeedTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name).resolve()
        self.main = self.base / "main"
        self.main.mkdir()
        git(self.main, "init", "-q")
        git(self.main, "commit", "-qm", "base", "--allow-empty")
        self.tree = self.base / "tree"
        git(self.main, "worktree", "add", "-q", "--detach", str(self.tree))
        self.donor = self.main / PACKAGES
        for name in ("repositories/a/HEAD", "artifacts/sentry/Sentry", "prebuilts/p",
                     "checkouts/a/.git/objects/info/alternates"):
            file = self.donor / name
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_text(f"{self.donor}/repositories/a" if "checkouts" in name else name)
        self.state(7)

    def state(self, version):
        (self.donor / "workspace-state.json").write_text(json.dumps({"version": version, "object": {
            "artifacts": [{"path": f"{self.donor}/artifacts/sentry", "url": "https://x/main"}],
            "dependencies": [{"location": f"{self.main}/macapp/GhosttyKit"},
                             {"location": f"{self.main}-other/macapp"}]}}))

    def seed(self, tree=None):
        result = subprocess.run(["python3", SCRIPT, tree or self.tree], capture_output=True, text=True)
        self.assertEqual((result.returncode, result.stderr), (0, ""))
        return result.stdout

    def leftovers(self):
        return [path.name for path in (self.tree / "macapp/DerivedData").glob(".SourcePackages-*")]

    def test_a_new_worktree_gets_packages_that_need_nothing_from_the_main_checkout(self):
        self.assertIn(f"Copied the Swift packages from {self.main}", self.seed())
        copy = self.tree / PACKAGES
        self.assertEqual((copy / "artifacts/sentry/Sentry").read_text(), "artifacts/sentry/Sentry")
        self.assertTrue((copy / "repositories/a/HEAD").is_file())
        self.assertFalse((copy / "checkouts").exists())
        listed = json.loads((copy / "workspace-state.json").read_text())["object"]
        self.assertEqual(listed["artifacts"], [{"path": f"{copy}/artifacts/sentry",
                                                "url": "https://x/main"}])
        self.assertEqual([one["location"] for one in listed["dependencies"]],
                         [f"{self.tree}/macapp/GhosttyKit", f"{self.main}-other/macapp"])
        shutil.rmtree(self.donor)
        for file in copy.rglob("*"):
            if file.is_file():
                self.assertNotIn(f"{self.main}/", file.read_text())
        self.assertEqual(self.leftovers(), [])

    def test_packages_already_there_are_never_touched(self):
        mine = self.tree / PACKAGES
        mine.mkdir(parents=True)
        self.assertEqual(self.seed(), "")
        self.assertEqual(list(mine.iterdir()), [])

    def test_the_main_checkout_and_one_with_nothing_to_give_do_nothing(self):
        self.assertEqual(self.seed(self.main), "")
        shutil.rmtree(self.donor)
        self.assertEqual(self.seed(), "")
        self.assertFalse((self.tree / PACKAGES).exists())

    def test_anything_unusual_leaves_the_build_to_download(self):
        def unreadable():
            (self.donor / "artifacts/sentry/Sentry").chmod(0)

        for name, change, said in (
            ("another layout", lambda: self.state(8), "version 8"),
            ("a broken list", lambda: (self.donor / "workspace-state.json").write_text("{"), "Not copying"),
            ("a file it can't copy", lambda: (self.state(7), unreadable()), "Permission denied"),
        ):
            with self.subTest(name):
                change()
                self.assertIn(said, self.seed())
                self.assertFalse((self.tree / PACKAGES).exists())
                self.assertEqual(self.leftovers(), [])

    def test_a_list_that_changes_during_the_copy_is_not_used(self):
        # A named pipe the copy blocks on would hang, so change the list from a wrapper of cp's work:
        # the script is loaded and its copy step replaced with one that edits the list afterwards.
        code = f"""
import importlib.util, pathlib, subprocess
spec = importlib.util.spec_from_file_location("seed", {str(SCRIPT)!r})
seed = importlib.util.module_from_spec(spec); spec.loader.exec_module(seed)
real = subprocess.run
def run(command, **options):
    result = real(command, **options)
    if command[0] == "/bin/cp":
        with open({str(self.donor / "workspace-state.json")!r}, "a") as file: file.write(" ")
    return result
seed.subprocess.run = run
seed.main(pathlib.Path({str(self.tree)!r}))
"""
        said = subprocess.run(["python3", "-c", code], capture_output=True, text=True, check=True).stdout
        self.assertIn("changed during the copy", said)
        self.assertFalse((self.tree / PACKAGES).exists())
        self.assertEqual(self.leftovers(), [])


if __name__ == "__main__":
    unittest.main()
