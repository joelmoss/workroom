"""Tests for uitest_evidence.py's reading of xcresulttool's test tree."""

import tempfile
import unittest
from pathlib import Path

from uitest_evidence import bundles_in, failures


def case(name, result, *messages):
    return {
        "nodeType": "Test Case",
        "nodeIdentifier": name,
        "result": result,
        "children": [{"nodeType": "Failure Message", "name": m} for m in messages],
    }


class FailuresTests(unittest.TestCase):
    def test_finds_failed_cases_at_any_depth_with_their_messages(self):
        tree = [
            {
                "nodeType": "Test Plan",
                "children": [
                    {
                        "nodeType": "Test Suite",
                        "children": [
                            case("A/testPasses()", "Passed"),
                            case("A/testFails()", "Failed", "first", "second"),
                        ],
                    },
                    case("B/testSkips()", "Skipped"),
                    case("B/testFails()", "Failed", "only"),
                ],
            }
        ]
        self.assertEqual(
            failures(tree), [("A/testFails()", "first\nsecond"), ("B/testFails()", "only")]
        )

    def test_none_failed_is_empty(self):
        self.assertEqual(failures([case("A/testPasses()", "Passed")]), [])


class BundlesInTests(unittest.TestCase):
    def test_finds_each_shards_bundle_but_nothing_inside_one(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            for shard in (1, 2):
                (root / f"xcresult-uitests-{shard}" / "Test.xcresult" / "Data").mkdir(parents=True)
            # A folder inside a bundle that happens to end in .xcresult is part of that bundle.
            (root / "xcresult-uitests-1" / "Test.xcresult" / "Inner.xcresult").mkdir()
            (root / "stray.xcresult").write_text("not a bundle")
            self.assertEqual(
                [p.relative_to(root).as_posix() for p in bundles_in(root)],
                ["xcresult-uitests-1/Test.xcresult", "xcresult-uitests-2/Test.xcresult"],
            )


if __name__ == "__main__":
    unittest.main()
