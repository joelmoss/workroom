"""tools_check reads the repo's pins and reports tools against them."""

import unittest

from makevars import make_value
import tools_check as tc


class PinParsingTests(unittest.TestCase):
    def test_every_pin_is_read_from_the_repo(self):
        pins = tc.parse_pins()
        self.assertEqual(pins["rust"], make_value("VCS_RUST"))
        self.assertEqual(pins["cargo-about"], make_value("CARGO_ABOUT_VERSION"))
        self.assertEqual(pins["cargo-nextest"], make_value("VCS_NEXTEST_VERSION"))
        for name in ("shellcheck", "jactionlint", "cargo-about", "cargo-nextest"):
            with self.subTest(name=name):
                self.assertRegex(pins[name], r"^\d+\.\d+\.\d+$")
        self.assertRegex(pins["xcode"], r"^\d+(\.\d+)*$")

    def test_no_go_toolchain_is_pinned(self):
        # Go retired with #682: contributors need only Rust and Swift toolchains.
        self.assertFalse({"go", "golangci-lint"} & set(tc.parse_pins()))


class CompareTests(unittest.TestCase):
    def test_same_version_is_ok(self):
        self.assertEqual(tc.compare("t", "1.2.3", "1.2.3", "h")[0], tc.OK)

    def test_two_part_pin_accepts_any_patch(self):
        self.assertEqual(tc.compare("t", "1.27.3", "1.27", "h")[0], tc.OK)
        self.assertEqual(tc.compare("t", "1.270.3", "1.27", "h")[0], tc.MISMATCH)

    def test_missing_and_mismatch_fail(self):
        self.assertEqual(tc.compare("t", None, "1.2.3", "h")[0], tc.MISSING)
        status, line = tc.compare("t", "1.2.2", "1.2.3", "install t 1.2.3")
        self.assertEqual(status, tc.MISMATCH)
        self.assertIn("local 1.2.2, pinned 1.2.3", line)

    def test_newer_is_a_note_only_when_allowed(self):
        self.assertEqual(tc.compare("t", "27.2", "27.1", "h", newer_is_note=True)[0], tc.NOTE)
        self.assertEqual(tc.compare("t", "27.2", "27.1", "h")[0], tc.MISMATCH)
        self.assertEqual(tc.compare("t", "26.9", "27.1", "h", newer_is_note=True)[0],
                         tc.MISMATCH)


class CargoNextestTests(unittest.TestCase):
    """vcs-test runs without cargo-nextest, so no state of it fails tools-check."""

    def check(self, stdout):
        real = tc.run
        tc.run = lambda command: stdout
        try:
            return tc.check_cargo_nextest("0.9.152")[0]
        finally:
            tc.run = real

    def test_missing_is_a_note_with_the_install_command(self):
        status, line = self.check(None)
        self.assertEqual(status, tc.NOTE)
        self.assertIn("cargo install --locked cargo-nextest@0.9.152", line)

    def test_pinned_is_ok_and_another_version_a_note(self):
        self.assertEqual(self.check("cargo-nextest 0.9.152 (26ebeda79 2026-11-13)\n")[0], tc.OK)
        self.assertEqual(self.check("cargo-nextest 0.9.100 (abc 2025-06-01)\n")[0], tc.NOTE)
        self.assertEqual(self.check("cargo-nextest 0.9.160 (abc 2026-12-01)\n")[0], tc.NOTE)


if __name__ == "__main__":
    unittest.main()
