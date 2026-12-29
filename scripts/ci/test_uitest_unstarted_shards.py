"""Tests for finding the nightly UI-test shards that never got a runner."""

import unittest

from uitest_unstarted_shards import unstarted_shards

LOST = "The job was not acquired by Runner of type hosted even after multiple attempts"


def job(shard, conclusion, steps=0, name=None):
    return {
        "id": shard,
        "name": name or f"uitests ({shard} of 4)",
        "conclusion": conclusion,
        "steps": [{"name": "Set up job"}] * steps,
    }


class UnstartedShards(unittest.TestCase):
    def test_only_shards_without_a_runner_are_found(self):
        jobs = [job(4, "cancelled"), job(3, "failure", steps=18), job(1, "cancelled"),
                job(2, "success", steps=18)]
        self.assertEqual(unstarted_shards(jobs, lambda _: [LOST]), [1, 4])

    def test_a_shard_that_timed_out_is_not_run_again(self):
        jobs = [job(4, "cancelled", steps=18)]
        self.assertEqual(unstarted_shards(jobs, lambda _: ["The operation was canceled."]), [])

    def test_a_queued_shard_a_person_cancelled_is_not_run_again(self):
        jobs = [job(1, "cancelled")]
        self.assertEqual(unstarted_shards(jobs, lambda _: ["The run was canceled by @someone."]), [])

    def test_other_jobs_are_ignored(self):
        jobs = [job(9, "cancelled", name="retry"), job(9, None, name="retry")]
        self.assertEqual(unstarted_shards(jobs, lambda _: [LOST]), [])


if __name__ == "__main__":
    unittest.main()
