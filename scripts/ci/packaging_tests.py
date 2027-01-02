"""Run the packaging tests for `make pre-push`, leaving out one that has passed on the same inputs.

    packaging_tests.py <test.sh>...

build-daemon_test.sh and cli-archives_test.sh build the workroom crate for release several times
over, which is minutes of a pre-push whose branch often changed nothing they read (a rebase, a
Makefile edit, a fix to another gate). A pass is remembered under a fingerprint of everything that
can change the result, and only an identical fingerprint leaves the test out:

- the files in INPUTS as they are on disk, committed or not;
- Cargo's own configuration, which it also reads from every folder above the checkout;
- the versions of the tools that build and sign, as the test would find them;
- the whole environment the test runs in, but for its PATH and scratch folder. That is not the
  caller's: `environment` makes a small one, so a variable nobody thought of can't reach the test,
  rather than reaching it unfingerprinted.

Anything that can't be read is no fingerprint, and the test runs. A pass counts only when the inputs
were the same before and after the run. PRE_PUSH_FULL=1 runs the tests whatever is remembered.
Passes are kept in the repository's shared git directory, so every worktree of it has them. CI never
reads them: a push to master runs both tests whole (ci-app.yml).
"""

import hashlib
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile

# Wider than what the tests read today, so that one reading another script stays covered. The crates'
# integration tests are built into no packaged binary, as ci-app.yml's packaging key has it.
INPUTS = ("vcs", ":(exclude,glob)vcs/crates/*/tests/**", "mk/vcs.mk", "third-party/about.toml",
          "scripts/third_party_notices.py", "macapp/Scripts", "macapp/Resources/ghostty",
          "macapp/Resources/daemon-bootstrap", "scripts/ci/packaging_tests.py")
KEPT = 50
# What the tests print, exiting 0, when a tool they need is missing.
SKIPPED = re.compile(r"_test: SKIP")


def environment(base=os.environ):
    """Everything the tests see. PATH starts with what the packaging scripts put first themselves and
    the system's folders, so the caller's adds only a tool that none of those has."""
    home = base["HOME"]
    env = {
        "HOME": home,
        "CARGO_HOME": base.get("CARGO_HOME", f"{home}/.cargo"),
        "RUSTUP_HOME": base.get("RUSTUP_HOME", f"{home}/.rustup"),
        "TMPDIR": base.get("TMPDIR", "/tmp"),
        "LANG": "en_US.UTF-8",
        "BUILD_DAEMON_TEST_DEBUG_ONLY": base.get("BUILD_DAEMON_TEST_DEBUG_ONLY", "0"),
    }
    env["PATH"] = ":".join(("/opt/homebrew/bin", "/usr/local/bin", f"{env['CARGO_HOME']}/bin",
                            f"{home}/.local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin",
                            base["PATH"]))
    return env


# The Zig both packaging scripts would build with, found as they find it: mise's copy of the pinned
# version, else the one on PATH. They refuse any other version, or none, so a pass says nothing once
# it changes.
ZIG = """zig=$(mise where "zig@$1" 2>/dev/null) || zig=
PATH="${zig:+$zig/bin:$zig:}$PATH" exec zig version"""


def tools(root, env):
    """What the tools say they are. Raises when one the tests need is missing."""
    rust = re.search(r"^VCS_RUST\s*:=\s*(\S+)", (root / "mk/vcs.mk").read_text(), re.M)[1]
    zig = re.search(r'^ZIG_VERSION="(.+)"', (root / "vcs/scripts/build-ghostty-vt.sh").read_text(),
                    re.M)[1]
    return [subprocess.run(command, env=env, cwd=root, check=True, capture_output=True).stdout
            for command in (
                ["sw_vers"], ["uname", "-m"], ["xcodebuild", "-version"],
                ["rustup", "run", rust, "rustc", "-vV"],
                ["rustup", "target", "list", "--installed", "--toolchain", rust],
                ["cargo-zigbuild", "--version"], ["python3", "--version"],
                ["/bin/sh", "-c", ZIG, "zig", zig],
                # Debug builds compile through it when it is installed.
                ["/bin/sh", "-c", "! command -v sccache >/dev/null || sccache --version"])]


def contents(path):
    """A file's mode and bytes, and where it links to if it is a link."""
    link = os.fsencode(os.readlink(path)) if path.is_symlink() else b""
    try:
        mode = path.stat().st_mode
    except FileNotFoundError:
        if link:
            raise
        return b"gone"
    if not stat.S_ISREG(mode):
        raise OSError(f"{path} is not a file")
    return b"%s%s " % (b"executable " if mode & 0o100 else b"file ", link) + path.read_bytes()


def cargo_configs(root, env):
    """Each configuration file Cargo merges when it runs in vcs/: its place in their order, which
    decides what wins and what its relative paths mean, and its contents."""
    vcs = root / "vcs"
    folders = [Path(env["CARGO_HOME"]), *(folder / ".cargo" for folder in (vcs, *vcs.parents))]
    files = (folder / name for folder in folders for name in ("config.toml", "config"))
    for place, file in enumerate(files):
        config = contents(file)
        if config == b"gone":
            continue
        if re.search(rb"\binclude\b", config):
            raise OSError(f"{file} includes other files")
        yield b"%d " % place + config


def fingerprint(root, test, env):
    """None when something can't be read, which no remembered pass matches."""
    digest = hashlib.sha256()

    def add(part):
        digest.update(b"%d:" % len(part) + part)

    try:
        listed = subprocess.run(
            ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", *INPUTS],
            cwd=root, check=True, capture_output=True).stdout
        add(os.fsencode(test))
        for name, value in sorted(env.items()):
            # These differ between terminals: what `tools` finds stands for the one, and no result
            # depends on the other.
            if name not in ("PATH", "TMPDIR"):
                add(os.fsencode(f"{name}={value}"))
        add(b"cargo's configuration")
        for config in cargo_configs(root, env):
            add(config)
        add(b"tools")
        for said in tools(root, env):
            add(said)
        for name in sorted(set(listed.split(b"\0")) - {b""}):
            add(name)
            add(contents(root / os.fsdecode(name)))
    except (OSError, subprocess.CalledProcessError, TypeError) as error:
        print(f"packaging-tests: can't tell whether {test} has passed already: {error}")
        return None
    return digest.hexdigest()


def passes_file(root):
    common = subprocess.check_output(
        ["git", "rev-parse", "--path-format=absolute", "--git-common-dir"], cwd=root, text=True)
    return Path(common.strip(), "packaging-tests-passed")


def remembered(file):
    return file.read_text().split() if file.exists() else []


def remember(file, key, passed):
    """Newest last. Replaced whole, so another worktree's run never reads half of it; of two runs
    ending together one may lose its entry, and that test runs again."""
    keys = [other for other in remembered(file) if other != key] + [key] * passed
    with tempfile.NamedTemporaryFile("w", dir=file.parent, prefix=file.name, delete=False) as new:
        new.write("".join(f"{one}\n" for one in keys[-KEPT:]))
    os.replace(new.name, file)


def run(root, test, env):
    """Whether it passed, its output passed through as it comes."""
    skipped = False
    with subprocess.Popen(["/bin/sh", test], cwd=root, env=env, text=True, errors="replace",
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as process:
        for line in process.stdout:
            print(line, end="", flush=True)
            skipped = skipped or bool(SKIPPED.search(line))
    if skipped:
        print(f"packaging-tests: {test} skipped its builds, so it tested nothing. Install what it "
              "names.")
    return process.returncode == 0 and not skipped


def main(tests, root):
    env = environment()
    file = passes_file(root)
    failed = []
    for test in tests:
        key = fingerprint(root, test, env)
        if key in remembered(file) and os.environ.get("PRE_PUSH_FULL") != "1":
            print(f"packaging-tests: {test} not run: it passed on these sources, tools and settings "
                  "(PRE_PUSH_FULL=1 runs it)", flush=True)
            continue
        print("sh", test, flush=True)
        passed = run(root, test, env)
        if not passed:
            failed.append(test)
        if key and (not passed or fingerprint(root, test, env) == key):
            remember(file, key, passed)
    if failed:
        print("packaging-tests: FAILED:", *failed)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:], Path(__file__).resolve().parents[2]))
