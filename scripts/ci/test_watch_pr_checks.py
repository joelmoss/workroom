"""Regression tests for CI waiting; all network calls and time are controlled."""

import copy
import json
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from watch_pr_checks import (FIELDS, SnapshotError, codex_reviewed, codex_state, gate, pr_reader,
                             read_snapshot, watch)


def check(name="app", status="completed", conclusion="success"):
    return {"__typename": "CheckRun", "name": name, "status": status,
            "conclusion": conclusion, "workflowName": "CI",
            "detailsUrl": f"https://github.com/owner/repo/actions/runs/1/job/{name}"}


def docs_job(run, conclusion="SUCCESS"):
    return {"__typename": "CheckRun", "name": "docs-site", "workflowName": "Docs site",
            "status": "COMPLETED" if conclusion else "IN_PROGRESS", "conclusion": conclusion,
            "detailsUrl": f"https://github.com/owner/repo/actions/runs/{run}/job/{run + 100}"}


def docs_run(run, number, conclusion, **changes):
    return {"html_url": f"https://github.com/owner/repo/actions/runs/{run}",
            "event": "pull_request", "workflow_id": 42, "run_number": number, "run_attempt": 1,
            "head_sha": "a" * 40, "head_branch": "topic", "head_repository": {"full_name": "owner/repo"},
            "pull_requests": [{"number": 1}], "conclusion": conclusion, **changes}


def docs_snapshot(jobs, runs=(), **changes):
    pr = snapshot(jobs, headRefName="topic", headRepository={"nameWithOwner": "owner/repo"}, **changes)
    with patch("watch_pr_checks.run_gh", side_effect=[
        json.dumps(pr), json.dumps({"workflow_runs": runs})
    ]):
        return read_snapshot("1")


def snapshot(checks=None, **changes):
    return {"number": 1, "url": "https://github.com/owner/repo/pull/1",
            "headRefOid": "a" * 40, "state": "OPEN", "isDraft": False,
            "mergeStateStatus": "CLEAN", "statusCheckRollup": checks or [], **changes}


class WatchTests(unittest.TestCase):
    def run_watch(self, snapshots, **options):
        clock = [0]
        index = [0]
        messages = []

        def read():
            value = snapshots[min(index[0], len(snapshots) - 1)]
            index[0] += 1
            if isinstance(value, Exception):
                raise value
            return copy.deepcopy(value)

        def sleep(seconds):
            clock[0] += seconds

        code = watch(read, messages.append, now=lambda: clock[0], sleep=sleep,
                     **{"interval": 1, "timeout": 15, "settle": 1, **options})
        return code, messages, clock[0]

    def test_failure_returns_while_other_jobs_are_still_running(self):
        code, messages, elapsed = self.run_watch([
            snapshot([check("rust", conclusion="failure"), check(status="in_progress", conclusion=None)])
        ])
        self.assertEqual(code, 1)
        self.assertEqual(elapsed, 0)
        self.assertIn("1 failed; 1 other checks still pending", messages[-1])
        self.assertTrue(any("/job/rust" in line for line in messages))

    def test_unchanged_checks_are_quiet(self):
        queued = snapshot([check(status="queued", conclusion=None)])
        code, messages, _ = self.run_watch([queued, queued, snapshot([check()])])
        self.assertEqual(code, 0)
        self.assertEqual(sum("CI / app" in line for line in messages), 2)

    def test_new_head_during_failure_confirmation_is_followed(self):
        newer = {"headRefOid": "b" * 40}
        code, messages, _ = self.run_watch([
            snapshot([check(conclusion="failure")]),
            snapshot([check(status="queued", conclusion=None)], **newer),
            snapshot([check()], **newer),
        ])
        self.assertEqual(code, 0)
        self.assertIn("b" * 40, messages[-1])

    def test_new_head_restarts_settle_window(self):
        code, _, elapsed = self.run_watch([
            snapshot([check()]), snapshot([check()], headRefOid="b" * 40),
        ], settle=2)
        self.assertEqual(code, 0)
        self.assertEqual(elapsed, 3)

    def test_late_check_during_confirmation_prevents_early_success(self):
        code, messages, elapsed = self.run_watch([
            snapshot([check()]),
            snapshot([check(), check("review", status="queued", conclusion=None)]),
            snapshot([check(), check("review")]),
        ], settle=0)
        self.assertEqual(code, 0)
        self.assertGreater(elapsed, 0)
        self.assertTrue(any(line.startswith("pending") and "review" in line for line in messages))

    def test_expected_check_can_register_after_other_jobs_finish(self):
        code, messages, _ = self.run_watch([
            snapshot([check()]), snapshot([check()]), snapshot([check(), check("review")]),
        ], expect=["review"], expect_grace=5)
        self.assertEqual(code, 0)
        self.assertIn("All expected checks have registered", messages)

    def test_missing_expected_check_fails_after_grace(self):
        code, messages, _ = self.run_watch([snapshot([check()])], expect=["review"], expect_grace=2)
        self.assertEqual(code, 1)
        self.assertIn("expected checks never registered: review", messages[-1])

    def test_draft_does_not_wait_for_review_bot_checks(self):
        code, _, _ = self.run_watch([snapshot([check()], isDraft=True)], expect=["review"])
        self.assertEqual(code, 0)

    def test_no_checks_is_not_success(self):
        code, _, _ = self.run_watch([snapshot()], registration_grace=2)
        self.assertEqual(code, 4)

    def test_neutral_and_skipped_are_reported_separately(self):
        code, messages, _ = self.run_watch([
            snapshot([check(conclusion="neutral"), check("docs-deploy", conclusion="skipped")])
        ])
        self.assertEqual(code, 0)
        self.assertIn("1 passed, 1 skipped", messages[-1])

    def test_legacy_status_does_not_hide_same_named_failed_check(self):
        code, _, _ = self.run_watch([snapshot([
            check(conclusion="failure"),
            {"__typename": "StatusContext", "context": "app", "state": "SUCCESS"},
        ])])
        self.assertEqual(code, 1)

    def test_optional_links_are_not_used_to_discard_duplicate_named_checks(self):
        failed = check(conclusion="failure")
        passed = check()
        failed["detailsUrl"] = passed["detailsUrl"] = ""
        code, _, _ = self.run_watch([snapshot([failed, passed])])
        self.assertEqual(code, 1)

    def test_relabel_waits_for_the_new_docs_run_and_counts_it_once(self):
        # PR #1010: the runs were created in the same second. Neither the API's order
        # nor a timestamp distinguishes the replacement.
        old = docs_job(10, "CANCELLED")
        cancelled = docs_run(10, 260, "cancelled")
        latest = docs_run(11, 261, "success")
        code, messages, elapsed = self.run_watch([
            docs_snapshot([old]),
            docs_snapshot([docs_job(11, None), old], [cancelled, docs_run(11, 261, None)]),
            docs_snapshot([old, docs_job(11)], [latest, cancelled]),
        ], expect=["docs-site"], settle=2)
        self.assertEqual(code, 0)
        self.assertEqual(elapsed, 4)
        self.assertTrue(any(line.startswith("replaced") and "/job/111" in line for line in messages))
        self.assertIn("1 passed, 0 skipped", messages[-1])

    def test_cancellation_without_a_replacement_fails_after_one_settle_window(self):
        old = docs_job(10, "CANCELLED")
        code, messages, elapsed = self.run_watch([
            docs_snapshot([old]), docs_snapshot([old, check()]),
        ], settle=2)
        self.assertEqual((code, elapsed), (1, 2))
        self.assertIn("1 failed", messages[-1])

    def test_cancelled_job_needs_an_unambiguous_newer_run_on_this_pr_head(self):
        old = docs_job(10, "CANCELLED")
        cancelled = docs_run(10, 260, "cancelled")
        for change in ({"head_sha": "b" * 40}, {"head_branch": "another"},
                       {"head_repository": {"full_name": "fork/repo"}},
                       {"event": "push"}, {"pull_requests": [{"number": 2}]},
                       {"workflow_id": 43}, {"run_attempt": 2}, {"run_number": 259},
                       {"run_number": 260}, {"html_url": "https://example.org/unrelated"}):
            with self.subTest(change=change):
                latest = dict(docs_run(11, 261, "success"), **change)
                current = docs_snapshot([old, docs_job(11)], [cancelled, latest])
                self.assertEqual(self.run_watch([current])[0], 1)

    def test_same_head_cannot_link_runs_without_a_unique_pr_on_both_sides(self):
        jobs = [docs_job(10, "CANCELLED"), docs_job(11)]
        this_pr = [{"number": 1}]
        both = [*this_pr, {"number": 2}]
        for old, new in (([], []), ([], this_pr), (this_pr, []), (both, this_pr), (this_pr, both)):
            with self.subTest(old=old, new=new):
                runs = [docs_run(10, 260, "cancelled", pull_requests=old),
                        docs_run(11, 261, "success", pull_requests=new)]
                self.assertEqual(self.run_watch([docs_snapshot(jobs, runs)])[0], 1)

    def test_duplicate_matrix_jobs_or_missing_urls_cannot_clear_a_cancellation(self):
        old = docs_job(10, "CANCELLED")
        new = docs_job(11)
        runs = [docs_run(10, 260, "cancelled"), docs_run(11, 261, "success")]
        sibling = dict(new, detailsUrl=new["detailsUrl"] + "2")
        for jobs in ([old, new, sibling], [old, dict(new, detailsUrl="")],
                     [old, dict(new, name="other")], [old, docs_job(11, "SKIPPED")]):
            with self.subTest(jobs=jobs):
                self.assertEqual(self.run_watch([docs_snapshot(jobs, runs)])[0], 1)

    def test_replacement_never_hides_a_failed_job_or_delays_failure(self):
        runs = [docs_run(10, 260, "cancelled"), docs_run(11, 261, "failure"),
                docs_run(12, 262, "success")]
        jobs = [docs_job(10, "CANCELLED"), docs_job(11, "FAILURE")]
        for current in (jobs, jobs + [docs_job(12)]):
            with self.subTest(jobs=current):
                code, messages, elapsed = self.run_watch([docs_snapshot(current, runs)])
                self.assertEqual((code, elapsed), (1, 0))
                self.assertTrue(any("/job/111" in line for line in messages))

    def test_replacement_disappearing_during_confirmation_prevents_a_pass(self):
        old = docs_job(10, "CANCELLED")
        runs = [docs_run(10, 260, "cancelled"), docs_run(11, 261, "success")]
        code, _, _ = self.run_watch([
            docs_snapshot([old, docs_job(11)], runs), docs_snapshot([old]),
        ], settle=0)
        self.assertEqual(code, 1)

    def test_unknown_check_type_does_not_issue_a_pass(self):
        code, _, _ = self.run_watch([snapshot([{"__typename": "FutureCheck"}])])
        self.assertEqual(code, 5)

    def test_timeout_is_not_success(self):
        code, messages, _ = self.run_watch(
            [snapshot([check(status="queued", conclusion=None)])], timeout=2
        )
        self.assertEqual(code, 3)
        self.assertIn("pending: CI / app", messages[-1])

    def test_conflict_closed_and_merged_states(self):
        for changes, wanted in (({"mergeStateStatus": "DIRTY"}, 2),
                                ({"state": "CLOSED"}, 1), ({"state": "MERGED"}, 0)):
            with self.subTest(changes=changes):
                code, _, _ = self.run_watch([snapshot(**changes)])
                self.assertEqual(code, wanted)

    def test_api_outage_has_one_notice_then_recovery(self):
        error = SnapshotError("connection lost", retry=True)
        code, messages, _ = self.run_watch([error, error, snapshot([check()])])
        self.assertEqual(code, 0)
        self.assertEqual(sum("retrying" in line for line in messages), 1)
        self.assertEqual(messages.count("GitHub connection restored"), 1)

    def test_permanent_and_prolonged_api_errors_do_not_issue_a_pass(self):
        for error in (SnapshotError("not authenticated"), SnapshotError("offline", retry=True)):
            with self.subTest(error=str(error)):
                code, _, _ = self.run_watch([error], outage=2)
                self.assertEqual(code, 5)

    def test_failed_confirmation_requests_do_not_reset_outage_budget(self):
        ok = snapshot([check()])
        error = SnapshotError("offline", retry=True)
        code, _, elapsed = self.run_watch([ok, error, ok, error, ok, error], settle=0, outage=2)
        self.assertEqual(code, 5)
        self.assertEqual(elapsed, 2)


class SnapshotTests(unittest.TestCase):
    @patch("watch_pr_checks.read_snapshot")
    def test_reader_pins_the_initial_pr_before_the_user_can_switch_branches(self, read):
        read.return_value = snapshot()
        reader = pr_reader(None, "owner/repo")
        reader()
        reader()
        self.assertEqual(read.call_args_list[0].args, (None, "owner/repo"))
        self.assertEqual(read.call_args_list[1].args, (snapshot()["url"], None))

    @patch("watch_pr_checks.subprocess.run")
    def test_read_uses_only_the_requested_pr_and_read_only_json_fields(self, run):
        run.return_value = SimpleNamespace(returncode=0, stdout=json.dumps(snapshot()), stderr="")
        self.assertEqual(read_snapshot("545", "joelmoss/workroom"), snapshot())
        self.assertEqual(run.call_args.args[0], [
            "gh", "pr", "view", "545", "--repo", "joelmoss/workroom", "--json", FIELDS,
        ])

    @patch("watch_pr_checks.subprocess.run")
    def test_invalid_payload_is_a_protocol_error(self, run):
        for payload in ("not JSON", "{}", "null"):
            with self.subTest(payload=payload):
                run.return_value = SimpleNamespace(returncode=0, stdout=payload, stderr="")
                with self.assertRaises(SnapshotError):
                    read_snapshot()

    @patch("watch_pr_checks.subprocess.run")
    def test_authentication_fails_fast_but_rate_limits_retry(self, run):
        for message, retry in (("HTTP 401: bad credentials", False),
                               ("HTTP 403: API rate limit exceeded", True)):
            run.return_value = SimpleNamespace(returncode=1, stdout="", stderr=message)
            with self.assertRaises(SnapshotError) as failure:
                read_snapshot()
            self.assertEqual(failure.exception.retry, retry)


HEAD = "a" * 40


def codex_comment(sha=HEAD, status="completed", any_findings=False, unresolved=False):
    state = {"code_review": {"commit_sha": sha, "has_any_findings": any_findings,
                             "has_unresolved_findings": unresolved, "status": status}}
    return {"body": f"<!-- codex-review-state:v1 {json.dumps(state)} -->\nsummary"}


def reviews_data(**changes):
    return {"inline": 0, "unresolved": 0, "reviews": [], "requested": [], **changes}


class GateTests(unittest.TestCase):
    def run_gate(self, states, data=None, timeout=10, heads=None):
        clock = [0]
        index = [0]
        messages = []

        def read():
            head = (heads or [HEAD])[min(index[0], len(heads or [HEAD]) - 1)]
            return snapshot(headRefOid=head)

        def read_codex(_):
            value = states[min(index[0], len(states) - 1)]
            index[0] += 1
            return codex_state([value] if value else [])

        def sleep(seconds):
            clock[0] += seconds

        code = gate(read, messages.append, read_codex=read_codex,
                    read_reviews=lambda _: data or reviews_data(), now=lambda: clock[0],
                    sleep=sleep, interval=1, timeout=timeout)
        return code, messages

    def test_clean_gate_exits_zero_with_summary(self):
        code, messages = self.run_gate([codex_comment()], reviews_data(inline=2))
        self.assertEqual(code, 0)
        self.assertIn("Inline review comments: 2 (0 unresolved threads)", messages)
        self.assertIn("Pending review requests: none", messages)
        self.assertIn("merge gate clean", messages[-1])

    def test_waits_while_codex_names_an_older_commit(self):
        code, messages = self.run_gate([codex_comment("b" * 40), codex_comment("b" * 40),
                                        codex_comment()])
        self.assertEqual(code, 0)
        self.assertEqual(sum("Waiting for Codex" in line for line in messages), 1)

    def test_in_progress_review_of_head_is_not_complete(self):
        code, _ = self.run_gate([codex_comment(status="in_progress"), codex_comment()])
        self.assertEqual(code, 0)

    def test_never_reviewed_head_times_out_with_code_7(self):
        code, messages = self.run_gate([codex_comment("b" * 40)], timeout=3)
        self.assertEqual(code, 7)
        self.assertIn("never reviewed head", messages[-1])
        self.assertIn("b" * 40, messages[-1])

    def test_missing_state_comment_times_out(self):
        code, _ = self.run_gate([None], timeout=3)
        self.assertEqual(code, 7)

    def test_unresolved_findings_exit_6(self):
        code, messages = self.run_gate([codex_comment(any_findings=True, unresolved=True)])
        self.assertEqual(code, 6)
        self.assertIn("findings: yes (unresolved)", messages[1])

    def test_pending_comments_reviews_and_requests_exit_8(self):
        human = {"user": {"login": "joel", "type": "User"}, "state": "CHANGES_REQUESTED"}
        bot = {"user": {"login": "codex[bot]", "type": "Bot"}, "state": "COMMENTED"}
        approved = {"user": {"login": "amy", "type": "User"}, "state": "APPROVED"}
        for data in (reviews_data(unresolved=1), reviews_data(reviews=[human]),
                     reviews_data(requested=["amy"])):
            with self.subTest(data=data):
                self.assertEqual(self.run_gate([codex_comment()], data)[0], 8)
        code, _ = self.run_gate([codex_comment()], reviews_data(reviews=[bot, approved]))
        self.assertEqual(code, 0)

    def test_head_moving_while_waiting_is_reported(self):
        code, messages = self.run_gate([codex_comment("b" * 40)], heads=[HEAD, "c" * 40])
        self.assertEqual(code, 1)
        self.assertIn("Head moved", messages[-1])

    def test_newest_state_comment_wins(self):
        state = codex_state([codex_comment("b" * 40), {"body": "chatter"}, codex_comment()])
        self.assertTrue(codex_reviewed(state, HEAD))


if __name__ == "__main__":
    unittest.main()
