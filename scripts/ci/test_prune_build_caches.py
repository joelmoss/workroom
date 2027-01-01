"""What the build cache prune deletes, and what it must leave, on throwaway folders."""

import contextlib
import fcntl
import io
import os
from pathlib import Path
import shutil
import signal
import subprocess
import tempfile
import time
import unittest
from unittest import mock

import prune_build_caches as prune


NOW = time.time()
# Above any pid macOS or Linux hands out.
DEAD = 99999999
TAG = ("Signature: 8a477f597d28d172789f06886806bc55\n"
       "# This file is a cache directory tag created by cargo.\n")
HASH = "0123456789abcdef"
OLDEST = f"2026.11.01_10-00-00-{DEAD}"
NESTED = "vcs/target/terminal-state/aarch64-apple-darwin/release"


def written(folder, days):
    for path in [*folder.rglob("*"), folder]:
        os.utime(path, (NOW - days * prune.DAY,) * 2, follow_symlinks=False)


def make(folder, *names, days=30):
    """`folder` holding files `names`, it and all in it last written `days` ago."""
    folder.mkdir(parents=True, exist_ok=True)
    for name in names:
        (folder / name).parent.mkdir(parents=True, exist_ok=True)
        (folder / name).write_text("x")
    written(folder, days)
    return folder


def replace(path, kind, spare):
    """Puts a link to a copy of `path`, a FIFO or an empty folder in its place."""
    shutil.move(path, spare)
    if kind == "link":
        path.symlink_to(spare)
    elif kind == "fifo":
        os.mkfifo(path)
    elif kind == "folder":
        path.mkdir()


class PruneTests(unittest.TestCase):
    def setUp(self):
        # An open or a lock that waits fails the test instead of hanging it.
        signal.alarm(60)
        self.addCleanup(signal.alarm, 0)
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name).resolve()
        self.checkout = self.tmp / "checkout"
        self.logs = self.checkout / "macapp/DerivedData/Logs/TestVM"
        self.debug = self.checkout / "vcs/target/debug"
        self.caches = self.tmp / "caches"
        self.arch = self.caches / "linux-lint/arm64"
        self.output = io.StringIO()

    def profile(self, path):
        """A Cargo profile folder in tagged target folders, holding one stale unit and session."""
        path.mkdir(parents=True)
        for folder in path.parents:
            (folder / "CACHEDIR.TAG").write_text(TAG)
            if folder.name == "target":
                break
        for lock in prune.CARGO_LOCKS:
            (path / lock).touch()
        make(path / "build/gix" / HASH, "fingerprint/lib", "out/lib.rlib")
        make(path / "incremental/gix-0evzb3zlp0zar", "s-a-b/dep-graph.bin", "s-a-b.lock")
        return path

    def runs(self, count=11, days=3, day=1, checkout=None):
        logs = (checkout or self.checkout) / "macapp/DerivedData/Logs/TestVM"
        return [make(logs / f"2026.11.{day:02}_10-00-{i:02}-{DEAD}",
                     "UITests.xcresult/Data/a", f"wr-uitest-1-{i}.tart.log", days=days)
                for i in range(count)]

    def lint_target(self, letter, days=30):
        target = make(self.arch / f"target-{letter * 12}", "debug/a")
        (target / "CACHEDIR.TAG").write_text(TAG)
        written(target, days)
        return target

    def prune(self, *commands, processes=None, roots=None, **options):
        pruner = prune.Pruner(now=NOW, processes=processes or (lambda: commands), **options)
        with contextlib.redirect_stdout(self.output), contextlib.redirect_stderr(self.output):
            pruner.run(roots or [self.checkout], self.caches)
        return pruner

    @contextlib.contextmanager
    def case(self, *case):
        """A subtest that leaves no folders behind for the next."""
        with self.subTest(case):
            yield
        for path in self.tmp.iterdir():
            if path.is_dir() and not path.is_symlink():
                shutil.rmtree(path)
            else:
                path.unlink()

    # Links

    def test_never_deletes_through_a_link(self):
        unit, session = f"{NESTED}/build/gix/{HASH}", f"{NESTED}/incremental/gix-0evzb3zlp0zar"
        levels = {str(p) for leaf in (f"macapp/DerivedData/Logs/TestVM/{OLDEST}", unit, session)
                  for p in [Path(leaf), *Path(leaf).parents] if str(p) != "."}
        for level in sorted(levels):
            with self.case(level):
                other = self.tmp / "other"
                for checkout in (self.checkout, other):
                    self.runs(checkout=checkout)
                    self.profile(checkout / NESTED)
                outside = self.tmp / "outside"
                replace(self.checkout / level, "link", outside)
                before = sorted(outside.rglob("*"))
                self.prune(roots=[self.checkout, other])
                self.assertEqual(sorted(outside.rglob("*")), before)
                self.assertTrue((self.checkout / level).is_symlink())
                # The same folders without the link do go.
                for path in (f"macapp/DerivedData/Logs/TestVM/{OLDEST}", unit, session):
                    self.assertFalse((other / path).exists(), path)

    def test_never_deletes_a_lint_target_through_a_link(self):
        for level in ("linux-lint", "linux-lint/arm64", f"linux-lint/arm64/target-{'a' * 12}"):
            with self.case(level):
                self.lint_target("a")
                outside = self.tmp / "outside"
                replace(self.caches / level, "link", outside)
                before = sorted(outside.rglob("*"))
                self.prune()
                self.assertEqual(sorted(outside.rglob("*")), before)

    def test_a_link_inside_a_deleted_folder_goes_and_its_destination_stays(self):
        self.profile(self.debug)
        outside = make(self.tmp / "outside", "kept")
        unit, run = self.debug / "build/gix" / HASH, self.runs()[0]
        for folder in (unit / "out", run / "UITests.xcresult"):
            (folder / "link").symlink_to(outside)
        written(unit, 30)
        written(run, 30)
        self.prune()
        self.assertFalse(unit.exists() or run.exists())
        self.assertTrue((outside / "kept").exists())

    def test_the_cache_folder_itself_may_be_behind_a_link(self):
        target = self.lint_target("a")
        replace(self.caches, "link", self.tmp / "outside")
        self.prune()
        self.assertFalse(target.exists())

    # Markers and locks

    def test_a_target_without_cargos_own_tag_is_left(self):
        for bad in ("link", "fifo", "folder", "missing", "", TAG.split("\n")[0] + "\n"):
            with self.case(bad):
                self.profile(self.debug)
                nested = self.profile(self.checkout / NESTED)
                target = self.lint_target("a")
                for i, tag in enumerate((nested.parent / "CACHEDIR.TAG", target / "CACHEDIR.TAG")):
                    if bad in ("link", "fifo", "folder", "missing"):
                        replace(tag, bad, self.tmp / f"spare{i}")
                    else:
                        tag.write_text(bad)
                written(target, 30)
                self.prune()
                self.assertTrue((nested / "build/gix" / HASH).exists() and target.exists())
                self.assertFalse((self.debug / "build/gix" / HASH).exists())

    def test_a_profile_with_a_bad_lock_is_left_and_the_rest_are_pruned(self):
        cases = [(lock, bad) for lock in prune.CARGO_LOCKS for bad in ("link", "fifo", "folder")]
        for lock, bad in [*cases, (prune.CARGO_LOCKS[0], "missing")]:
            with self.case(lock, bad):
                self.profile(self.debug)
                nested = self.profile(self.checkout / NESTED)
                replace(self.debug / lock, bad, self.tmp / "spare")
                self.assertTrue(self.prune().complete)
                self.assertTrue((self.debug / "build/gix" / HASH).exists())
                self.assertFalse((nested / "build/gix" / HASH).exists())

    # What is and isn't Cargo's

    def test_deletes_stale_cargo_folders_and_leaves_recent_ones(self):
        self.profile(self.debug)
        stale = [make(self.debug / path, name, days=8) for path, name in (
            (f"build/unicode-normalization/{HASH}", "out/lib"), (f"build/libz/{HASH}", "run/output"))]
        fresh = [make(self.debug / "build/workroom" / HASH, "out/a", "fingerprint/b", days=6),
                 make(self.debug / "incremental/workroom-1evzb3zlp0zar", "s-a/b", days=1)]
        # One recent file keeps its whole unit.
        mixed = make(self.debug / "build/wr/0000000000000000", "out/deep/a", "fingerprint/b")
        os.utime(mixed / "out/deep/a", (NOW, NOW))
        self.assertTrue(self.prune().complete)
        self.assertFalse(any(p.exists() for p in stale))
        self.assertTrue(all(p.exists() for p in [*fresh, mixed]))

    def test_our_own_crates_go_sooner_than_the_rest(self):
        self.profile(self.debug)
        # The package's name, not its folder's or its binary's.
        manifest = self.checkout / "vcs/crates/workroomd/Cargo.toml"
        manifest.parent.mkdir(parents=True)
        manifest.write_text('[package]\nname = "workroom"\nversion = "1.0.0"\n\n[[bin]]\nname = "gix"\n')
        gone = [make(self.debug / "build/workroom" / HASH, "out/a", days=3),
                make(self.debug / "incremental/a_test-1evzb3zlp0zar", "s-a/b", days=3)]
        kept = [make(self.debug / "build/workroom/0000000000000000", "out/a", days=1),
                make(self.debug / "incremental/workroom-1evzb3zlp0zar", "s-a/b", days=1),
                make(self.debug / "build/gix/0000000000000000", "out/a", days=3),
                make(self.debug / "build/workroomd" / HASH, "out/a", days=3)]
        self.assertTrue(self.prune().complete)
        self.assertFalse(any(p.exists() for p in gone))
        self.assertTrue(all(p.exists() for p in kept))

    def test_a_crate_it_cannot_read_safely_keeps_the_longer_limit(self):
        self.profile(self.debug)
        unit = make(self.debug / "build/gix" / HASH, "out/a", days=3)
        crate = self.checkout / "vcs/crates/gix"
        manifest = crate / "Cargo.toml"
        for path, kind in ((manifest, "link"), (manifest, "fifo"), (manifest, "folder"),
                           (crate, "link"), (crate.parent, "link")):
            with self.subTest(path=path.name, kind=kind):
                crate.mkdir(parents=True)
                manifest.write_text('[package]\nname = "gix"\n')
                self.assertEqual(prune.own_packages(self.checkout / "vcs"), {"gix"})
                spare = self.tmp / "spare"
                replace(path, kind, spare)
                self.assertEqual(prune.own_packages(self.checkout / "vcs"), set())
                self.assertTrue(self.prune().complete)
                self.assertTrue(unit.exists())
                if crate.parent.is_symlink():
                    crate.parent.unlink()
                else:
                    shutil.rmtree(crate.parent)
                shutil.rmtree(spare) if spare.is_dir() else spare.unlink()

    def test_leaves_what_cargo_did_not_make(self):
        self.profile(self.debug)
        kept = [make(self.debug / path, *names) for path, *names in (
            (f"build/a/{HASH}", "out/lib", "notes.txt"), (f"build/b/{HASH}",),
            (f"build/c/{HASH[1:]}", "out/lib"), (f"build/d/{HASH.upper()}", "out/lib"),
            (f"build/gix-{HASH}", "out/lib"), ("deps", "libgix.rlib"), (".fingerprint", "gix-0/lib"),
            ("incremental/gix-1evzb3zlp0zar", "s-a/b", "notes.txt"),
            ("incremental/my-notes", "s-a/b"), ("bin", "workroom"))]
        self.prune()
        for path in kept:
            self.assertTrue(path.exists(), path)
        self.assertFalse((self.debug / "build/gix" / HASH).exists())

    def test_a_delete_cut_short_never_leaves_a_fingerprint_without_its_output(self):
        unit = self.profile(self.debug) / "build/gix" / HASH
        delete = shutil.rmtree

        def once(path):
            delete(path)
            raise KeyboardInterrupt

        shutil.rmtree(self.debug / "incremental")
        with mock.patch.object(prune.shutil, "rmtree", once), self.assertRaises(KeyboardInterrupt):
            self.prune()
        self.assertEqual(os.listdir(unit), ["out"])

    # Cargo and lint runs in progress

    def test_leaves_a_profile_cargo_holds(self):
        self.profile(self.debug)
        for lock in prune.CARGO_LOCKS:
            with open(self.debug / lock) as held:
                fcntl.flock(held, fcntl.LOCK_EX)
                self.assertFalse(self.prune().complete)
        self.assertTrue((self.debug / "build/gix" / HASH).exists())

    def test_looks_for_a_running_cargo_once_it_holds_the_lock(self):
        self.profile(self.debug)

        def nextest():
            with open(self.debug / ".cargo-lock") as lock, self.assertRaises(BlockingIOError):
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return ["/x/bin/cargo-nextest nextest run"]

        self.assertFalse(self.prune(processes=nextest).complete)
        self.assertTrue((self.debug / "build/gix" / HASH).exists())
        self.assertTrue(self.prune("vim cargo").complete)
        self.assertFalse((self.debug / "build/gix" / HASH).exists())

    def test_deletes_only_idle_lint_targets(self):
        stale, fresh = self.lint_target("a", days=8), self.lint_target("b", days=6)
        mixed = self.lint_target("c")
        os.utime(mixed / "debug/a", (NOW, NOW))
        others = [make(self.arch / name, "debug/a") for name in ("cargo", "target-aaaaaaaaaaaa-old")]
        misplaced = make(self.arch.parent / "target-dddddddddddd", "debug/a")
        for folder in (*others, misplaced):
            (folder / "CACHEDIR.TAG").write_text(TAG)
            written(folder, 30)
        self.prune("bash vcs/scripts/lint-linux.sh 1.100.1")
        self.assertTrue(stale.exists())
        self.prune()
        self.assertFalse(stale.exists())
        self.assertTrue(all(p.exists() for p in (fresh, mixed, misplaced, *others)))

    def test_leaves_a_lint_target_whose_run_starts_during_the_prune(self):
        targets = [self.lint_target(letter) for letter in "ab"]

        def processes():
            left = [t for t in targets if t.exists()]
            return [f"docker run --env CARGO_TARGET_DIR=/cache/{left[0].name}"] if len(left) == 1 else []

        self.prune(processes=processes)
        self.assertEqual(sum(t.exists() for t in targets), 1)

    # UI-test runs

    def test_keeps_the_newest_runs_and_every_run_of_the_last_day(self):
        old = self.runs(14)
        self.prune()
        self.assertEqual([r.exists() for r in old], [False] * 4 + [True] * 10)
        self.runs(12, days=0.5, day=2)
        self.prune()
        self.assertEqual(sum(1 for _ in self.logs.iterdir()), 12)

    def test_leaves_runs_someone_kept_and_one_still_running(self):
        kept = [make(self.logs / name, *names) for name, *names in (
            ("967-check", "UITests.xcresult/a"), (f"{OLDEST}-keep", "UITests.xcresult/a"),
            (f"2026.10.01_10-00-00-{DEAD}", "UITests.xcresult/a", "shot.png"),
            (f"2026.10.01_10-00-01-{os.getpid()}", "products.tar"))]
        oldest = self.runs()[0]
        self.prune()
        self.assertTrue(all(p.exists() for p in kept))
        self.assertFalse(oldest.exists())

    # The command

    def main(self, *args, ci=""):
        env = {"XDG_CACHE_HOME": str(self.tmp / "xdg"), "CI": ci}
        with mock.patch.object(prune, "ROOT", self.checkout), mock.patch.dict(os.environ, env), \
                contextlib.redirect_stdout(self.output):
            prune.main(args)

    def git_checkout(self):
        env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        subprocess.run(["git", "init", "-q", str(self.checkout)], check=True, env=env)

    def test_daily_runs_once_a_day_and_never_in_ci_and_a_dry_run_deletes_nothing(self):
        self.git_checkout()
        first = self.runs()[0]
        self.main("--daily", ci="true")
        self.main("--dry-run")
        self.assertIn("1 UI-test runs", self.output.getvalue())
        self.assertTrue(first.exists())
        self.main("--daily")
        self.assertFalse(first.exists())
        first = self.runs()[0]
        self.main("--daily")
        self.assertTrue(first.exists())
        self.main()
        self.assertFalse(first.exists())

    def test_a_stamp_that_is_not_a_file_stops_the_prune(self):
        self.git_checkout()
        first = self.runs()[0]
        stamp = self.tmp / "xdg/workroom/prune-build-caches.stamp"
        stamp.parent.mkdir(parents=True)
        for kind in ("link", "fifo"):
            stamp.write_text("123")
            replace(stamp, kind, self.tmp / "outside")
            with self.assertRaises(OSError):
                self.main("--daily")
            self.assertEqual((self.tmp / "outside").read_text(), "123")
            stamp.unlink()
        self.assertTrue(first.exists())


if __name__ == "__main__":
    unittest.main()
