"""Tests for the nightly UI-test run's shard selection."""

import tempfile
import unittest
from pathlib import Path

from uitest_shard import declared_classes, shard_flags

CLASSES = {"A", "B", "C", "D", "E"}


def only(flags):
    return [f.split(":", 1)[1] for f in flags if f.startswith("-only-testing:")]


class DeclaredClasses(unittest.TestCase):
    def test_finds_test_case_classes_and_nothing_else(self):
        with tempfile.TemporaryDirectory() as d:
            Path(d, "A.swift").write_text(
                "import XCTest\n\nfinal class AUITests: XCTestCase {\n}\n"
                "private final class Helper: NSObject, XCTestObservation {}\n"
            )
            Path(d, "B.swift").write_text("class BUITests : XCTestCase {}\n")
            Path(d, "notes.txt").write_text("final class CUITests: XCTestCase {}\n")
            self.assertEqual(declared_classes(Path(d)), {"AUITests", "BUITests"})

    def test_the_real_target_declares_classes(self):
        self.assertIn("AgentsTabUITests", declared_classes())


class ShardFlags(unittest.TestCase):
    def test_every_class_runs_in_exactly_one_shard(self):
        seen = [t for s in (1, 2, 3) for t in only(shard_flags(s, 3, [], CLASSES))]
        self.assertEqual(sorted(seen), [f"WorkroomAppUITests/{c}" for c in sorted(CLASSES)])

    def test_shards_take_every_nth_sorted_class(self):
        self.assertEqual(
            only(shard_flags(2, 2, [], CLASSES)), ["WorkroomAppUITests/B", "WorkroomAppUITests/D"]
        )

    def test_shared_flags_reach_every_shard(self):
        flags = ["-skip-testing:WorkroomAppUITests/A/testSlow", "-test-timeouts-enabled", "YES"]
        for s in (1, 2):
            self.assertEqual(shard_flags(s, 2, flags, CLASSES)[:3], flags)

    def test_a_class_skipped_whole_is_not_shared_out(self):
        flags = ["-skip-testing:WorkroomAppUITests/A"]
        seen = [t for s in (1, 2) for t in only(shard_flags(s, 2, flags, CLASSES))]
        self.assertNotIn("WorkroomAppUITests/A", seen)
        self.assertEqual(len(seen), 4)

    def test_a_skipped_test_keeps_its_class_in_the_run(self):
        flags = ["-skip-testing:WorkroomAppUITests/A/testSlow"]
        seen = [t for s in (1, 2) for t in only(shard_flags(s, 2, flags, CLASSES))]
        self.assertIn("WorkroomAppUITests/A", seen)

    def test_a_selections_only_testing_entries_are_split_by_class(self):
        flags = [
            "-only-testing:WorkroomAppUITests/B/testOne",
            "-only-testing:WorkroomAppUITests/A",
            "-only-testing:WorkroomAppUITests/B/testTwo",
        ]
        self.assertEqual(only(shard_flags(1, 2, flags, CLASSES)), ["WorkroomAppUITests/A"])
        self.assertEqual(
            only(shard_flags(2, 2, flags, CLASSES)),
            ["WorkroomAppUITests/B/testOne", "WorkroomAppUITests/B/testTwo"],
        )

    def test_the_target_alone_shares_out_every_class(self):
        flags = ["-only-testing:WorkroomAppUITests", "-skip-testing:WorkroomAppUITests/E"]
        seen = [t for s in (1, 2) for t in only(shard_flags(s, 2, flags, CLASSES))]
        self.assertEqual(sorted(seen), [f"WorkroomAppUITests/{c}" for c in "ABCD"])
        self.assertIn("-skip-testing:WorkroomAppUITests/E", shard_flags(2, 2, flags, CLASSES))

    def test_a_shard_with_no_class_gets_no_flags(self):
        flags = ["-only-testing:WorkroomAppUITests/A", "-test-timeouts-enabled", "YES"]
        self.assertEqual(shard_flags(2, 3, flags, CLASSES), [])

    def test_a_shard_out_of_range_is_refused(self):
        with self.assertRaises(ValueError):
            shard_flags(0, 2, [], CLASSES)


if __name__ == "__main__":
    unittest.main()
