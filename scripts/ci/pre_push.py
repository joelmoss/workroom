"""Run the local gates for a proposed push, using the same selectors as pull requests.

CI runs no macOS job for this repository's own pull requests to master, so a pass here is their
only macOS check before the merge. A pass on a clean, up-to-date checkout is recorded for its
commit. `--status`, run after the push, reports it to GitHub as the commit status `local / macos`.
"""

from concurrent.futures import ThreadPoolExecutor, as_completed
import os
from pathlib import Path
import subprocess
import sys

from changed_areas import (ALL, ARCHIVES_TEST, DAEMON_TEST, RELEASE_INPUTS, app_tests, areas,
                           jobs_for, needs_mac_daemon, package_paths, rust_tests)

STATUS = "local / macos"
# The big suites and the packaging builds, which each use every core for a minute or so: they run one
# at a time. Every other gate runs beside the rest first. That includes the linters and docs-check,
# which compile, and mostly wait for each other on Cargo's lock.
ALONE = {"app-test-packaging", "vcs-test", "app-package-test", "app-test-supervisor",
         "app-test-gate"}


def git(*args, cwd="."):
    return subprocess.check_output(["git", *args], cwd=cwd, text=True).strip()


def clean_head(root="."):
    """HEAD when the checkout holds exactly that commit, untracked files included, else None."""
    return None if git("status", "--porcelain", cwd=root) else git("rev-parse", "HEAD", cwd=root)


def record_file(root="."):
    """In the worktree's own git directory, so workrooms don't share it."""
    return Path(root, git("rev-parse", "--git-path", "pre-push-passed", cwd=root))


def post_status():
    record = record_file()
    passed = record.read_text().strip() if record.exists() else None
    head = clean_head()
    if head is None:
        print("pre-push-status: the checkout has uncommitted changes. Commit them and run make "
              "pre-push, or set them aside.")
        return 1
    if passed != head:
        print(f"pre-push-status: no recorded pass for HEAD {head}. Rebase onto origin/master and "
              "run make pre-push.")
        return 1
    # The gates take minutes, long enough for another branch to land.
    if subprocess.run(["git", "fetch", "--quiet", "origin", "master"]).returncode:
        print("pre-push-status: couldn't fetch origin/master to check the branch isn't behind.")
        return 1
    if subprocess.run(["git", "merge-base", "--is-ancestor", "origin/master", head]).returncode:
        print("pre-push-status: origin/master moved on since the pass. Rebase onto it and run make "
              "pre-push.")
        return 1
    macos = subprocess.check_output(["sw_vers", "-productVersion"], text=True).strip()
    xcode = " ".join(subprocess.check_output(["xcodebuild", "-version"], text=True).split())
    if subprocess.run(["gh", "api", "--silent", f"repos/{{owner}}/{{repo}}/statuses/{head}",
                       "-f", "state=success", "-f", f"context={STATUS}",
                       "-f", f"description=make pre-push passed on macOS {macos}, {xcode}"]).returncode:
        print(f"pre-push-status: GitHub refused the status. Push {head} first.")
        return 1
    print(f"pre-push-status: reported {STATUS} for {head}")
    return 0


def gate_env():
    """The environment every gate runs in. A Workroom terminal's own variables reach the daemons and
    shells the tests start, and CI has none: an agent's WORKROOM_AGENT_* failed a test of what a
    session's shell sees."""
    return {key: value for key, value in os.environ.items() if not key.startswith("WORKROOM_")}


def changed_paths(root=".", since="origin/master"):
    # Compare each layer separately: even an unstaged revert must not hide an edit in the push.
    paths = set()
    for command in (
        ["diff", "--name-only", "--no-renames", since, "HEAD"],
        ["diff", "--name-only", "--no-renames", "--cached"],
        ["diff", "--name-only", "--no-renames"],
        ["ls-files", "--others", "--exclude-standard"],
    ):
        data = subprocess.check_output(["git", *command, "-z"], cwd=root)
        paths.update(os.fsdecode(path) for path in data.split(b"\0") if path)
    return sorted(paths)


def gates(paths):
    jobs = areas(paths)
    # Branch pushes run release packaging in CI. Exercise it locally for changes to packaging
    # itself, for shared/unknown inputs and on explicit full runs.
    packaging = not paths or any(
        path in RELEASE_INPUTS or jobs_for(path) == ALL for path in paths)
    if packaging or jobs["scripts"] or jobs["builds"]:
        yield ["app-test-scripts", f"APP_SCRIPT_TESTS_SKIP={DAEMON_TEST} {ARCHIVES_TEST}"]
    yield ["ci-scripts-test"]
    yield ["docs-site-check"]
    if jobs["site"] or jobs["rust"]:
        if jobs["site"] and not jobs["rust"]:
            yield ["docs-check", "SITE_TEST_FLAGS="]
        else:
            yield ["docs-check"]
        yield ["site-js-test"]
    if jobs["rust"]:
        yield ["vcs-lint"]
        yield ["vcs-lint-linux"]
        targets = rust_tests(paths)
        yield ["vcs-test", f"VCS_TEST_FLAGS={targets}"]
        yield ["notices-check"]
    if jobs["app"] or jobs["scripts"] or jobs["packages"]:
        yield ["app-lint"]
    if jobs["packages"]:
        yield ["app-package-test", f"CI_PACKAGE_PATHS={package_paths(paths)}"]
    if packaging:
        yield ["app-test-packaging", f"PACKAGING_TESTS={DAEMON_TEST} {ARCHIVES_TEST}"]
    elif jobs["builds"]:
        yield ["app-test-packaging", f"PACKAGING_TESTS={DAEMON_TEST}",
               "BUILD_DAEMON_TEST_DEBUG_ONLY=1"]
    if jobs["app"]:
        # The app job's macOS-only Rust tests need no gate of their own: vcs-test runs them on this
        # Mac whenever anything they read changes.
        if needs_mac_daemon(paths):
            yield ["app-test-supervisor"]
        yield ["app-test-gate", f"CI_APP_TESTS={app_tests(paths)}"]


def run_gates(make, planned, env):
    """The names of the gates that failed, in the order planned."""
    codes = {}
    light = [args for args in planned if args[0] not in ALONE]
    print("pre-push: together:", *(args[0] for args in light), flush=True)
    with ThreadPoolExecutor(len(light)) as pool:
        runs = {pool.submit(subprocess.run, [make, "--no-print-directory", *args], env=env,
                            text=True, errors="replace", stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT): args
                for args in light}
        # Each one's output whole, as it ends, so they don't interleave.
        for run in as_completed(runs):
            args, result = runs[run], run.result()
            codes[args[0]] = result.returncode
            print("== make", *args)
            print(result.stdout, end="", flush=True)
    for args in planned:
        if args[0] in ALONE:
            print("== make", *args, flush=True)
            codes[args[0]] = subprocess.run([make, "--no-print-directory", *args],
                                            env=env).returncode
    return [args[0] for args in planned if codes[args[0]]]


def main(make, merges):
    record = record_file()
    record.unlink(missing_ok=True)
    head = clean_head()
    paths = []
    if os.environ.get("PRE_PUSH_FULL") != "1":
        try:
            paths = changed_paths()
        except subprocess.CalledProcessError:
            print("pre-push: cannot read the diff, running all gates")
    failed = ["merge-commits"] if int(merges) else []
    failed += run_gates(make, list(gates(paths)), gate_env())
    if failed:
        print("pre-push: FAILED:", *failed)
        return 1
    print("pre-push: every gate passed")
    # Agents and editors keep working while the gates run, so look again.
    if os.environ.get("PRE_PUSH_RECORD") == "0":
        print("pre-push: pass not recorded: couldn't fetch origin/master")
    elif head is None or clean_head() != head:
        print("pre-push: pass not recorded: the checkout had uncommitted changes or HEAD moved")
    else:
        record.write_text(head + "\n")
        print(f"pre-push: recorded for {head}. After pushing it, run make pre-push-status")
    return 0


if __name__ == "__main__":
    sys.exit(post_status() if sys.argv[1:] == ["--status"] else main(*sys.argv[1:]))
