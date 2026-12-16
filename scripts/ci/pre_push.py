"""Run the local gates for a proposed push, using the same selectors as pull requests."""

import os
import subprocess
import sys

from changed_areas import areas, package_paths, rust_tests


def changed_paths(root="."):
    # Compare each layer separately: even an unstaged revert must not hide an edit in the push.
    paths = set()
    for command in (
        ["diff", "--name-only", "--no-renames", "origin/master", "HEAD"],
        ["diff", "--name-only", "--no-renames", "--cached"],
        ["diff", "--name-only", "--no-renames"],
        ["ls-files", "--others", "--exclude-standard"],
    ):
        data = subprocess.check_output(["git", *command, "-z"], cwd=root)
        paths.update(os.fsdecode(path) for path in data.split(b"\0") if path)
    return sorted(paths)


def gates(paths):
    jobs = areas(paths)
    # Only master runs release packaging in CI. Exercise it locally for changes to packaging
    # itself, for shared/unknown inputs and on explicit full runs.
    archives = "macapp/Scripts/cli-archives_test.sh"
    packaging = all(jobs.values()) or any(path.startswith((
        "macapp/Scripts/cli-archives", "macapp/Scripts/build-daemon", "macapp/Scripts/notarize",
    )) for path in paths)
    if packaging or jobs["scripts"] or jobs["builds"]:
        options = []
        if not packaging:
            skip = [archives]
            if jobs["builds"]:
                options.append("BUILD_DAEMON_TEST_DEBUG_ONLY=1")
            else:
                skip.append("macapp/Scripts/build-daemon_test.sh")
            options.append("APP_SCRIPT_TESTS_SKIP=" + " ".join(skip))
        yield ["app-test-scripts", *options]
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


def main(make, merges):
    paths = []
    if os.environ.get("PRE_PUSH_FULL") != "1":
        try:
            paths = changed_paths()
        except subprocess.CalledProcessError:
            print("pre-push: cannot read the diff, running all gates")
    failed = ["merge-commits"] if int(merges) else []
    for args in gates(paths):
        print("== make", *args, flush=True)
        if subprocess.run([make, "--no-print-directory", *args]).returncode:
            failed.append(args[0])
    if failed:
        print("pre-push: FAILED:", *failed)
        return 1
    print("pre-push: every gate passed")
    return 0


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:]))
