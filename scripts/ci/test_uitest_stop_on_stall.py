"""Tests for stopping a UI-test run once XCTest can't launch the app."""

import io
import time
import unittest

from uitest_stop_on_stall import run

STALL = "echo \"error: Application 'x' does not have a process ID\""
TIMEOUT = "echo \"Test Case '-[T.C a]' exceeded execution time allowance of 10 minutes.\""
PASS = "echo \"Test Case '-[T.C b]' passed (1.0 seconds).\""


class StopOnStall(unittest.TestCase):
    def test_a_run_that_does_not_stall_keeps_its_output_and_status(self):
        for status in (0, 65):
            out = io.BytesIO()
            self.assertEqual(run(["sh", "-c", f"echo one; echo two >&2; exit {status}"], out), status)
            self.assertEqual(out.getvalue(), b"one\ntwo\n")

    def test_a_stalled_run_is_stopped_with_its_children_and_fails(self):
        out = io.BytesIO()
        start = time.monotonic()
        # Reported while the child runs, as xcodebuild's is: a shell just starting one can lose an
        # interrupt.
        command = f"(sleep 0.5; {STALL}) & sh -c 'sleep 60; echo late'; exit 0"
        self.assertEqual(run(["sh", "-c", command], out), 1)
        self.assertLess(time.monotonic() - start, 20)
        self.assertIn(b"::error::", out.getvalue())
        self.assertNotIn(b"late", out.getvalue())

    def test_two_tests_in_a_row_using_up_their_time_is_a_stall(self):
        out = io.BytesIO()
        self.assertEqual(run(["sh", "-c", f"(sleep 0.5; {TIMEOUT}; {TIMEOUT}) & sleep 60"], out), 1)
        self.assertIn(b"::error::", out.getvalue())

    def test_slow_tests_with_a_pass_between_them_are_not_a_stall(self):
        out = io.BytesIO()
        self.assertEqual(run(["sh", "-c", f"{TIMEOUT}; {PASS}; {TIMEOUT}; exit 65"], out), 65)
        self.assertNotIn(b"::error::", out.getvalue())

    def test_a_stalled_run_that_ignores_the_interrupt_is_killed(self):
        start = time.monotonic()
        command = ["sh", "-c", f"trap '' INT; {STALL}; sleep 60"]
        self.assertEqual(run(command, io.BytesIO(), grace=1), 1)
        self.assertLess(time.monotonic() - start, 20)


if __name__ == "__main__":
    unittest.main()
