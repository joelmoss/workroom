#!/usr/bin/env python3
"""Prints the shards of a nightly-uitests.yml run that GitHub never gave a runner, as a JSON list.

When no hosted macOS runner comes free in about 15 minutes, GitHub cancels the job with no step
run. The workflow starts those shards again in a run of their own. A shard that ran, and failed or
timed out, is not one of them: running it again could hide a real failure.

Usage: uitest_unstarted_shards.py <run-id>
  Needs `gh`, authenticated, with GH_REPO set or run in a checkout.
"""

import json
import re
import subprocess
import sys

JOB = re.compile(r"^uitests \((\d+) of \d+\)$")
NOT_ACQUIRED = "was not acquired by Runner"


def unstarted_shards(jobs, annotations):
    """The shards among `jobs` that got no runner. `annotations(job_id)` lists a job's messages.

    Only the message tells one from a job a person cancelled while it was queued.
    """
    found = []
    for job in jobs:
        shard = JOB.match(job["name"])
        if not shard or job["conclusion"] in (None, "success", "skipped") or job["steps"]:
            continue
        if any(NOT_ACQUIRED in message for message in annotations(job["id"])):
            found.append(int(shard.group(1)))
    return sorted(found)


def gh_lines(path, query):
    """`query`'s results over every page of an API path, one JSON value a line."""
    out = subprocess.run(
        ["gh", "api", "--paginate", path, "--jq", query],
        check=True, stdout=subprocess.PIPE, text=True,
    ).stdout
    return [json.loads(line) for line in out.splitlines() if line]


def main(run_id):
    repo = "repos/{owner}/{repo}"
    jobs = gh_lines(
        f"{repo}/actions/runs/{run_id}/jobs", ".jobs[] | {id, name, conclusion, steps} | tojson"
    )
    print(json.dumps(unstarted_shards(
        jobs,
        lambda job: gh_lines(f"{repo}/check-runs/{job}/annotations", ".[].message | tojson"),
    )))


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    main(sys.argv[1])
