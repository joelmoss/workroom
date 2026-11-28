"""`make tools-check`: compare this machine's tools with the versions the repo pins.

Read-only. Every pin is read from where the repo already records it (ci-actions.yml, mk/vcs.mk and
mk/notices.mk through make, the setup-app-build composite); none is written here.
Tools are found on PATH however they were installed (Homebrew, rustup, cargo, mise, ...).
Prints one line per tool and exits non-zero when a tool is missing or at another version.
"""

from pathlib import Path
import re
import shutil
import subprocess
import sys

from makevars import make_value

ROOT = Path(__file__).resolve().parents[2]

OK, MISSING, MISMATCH, NOTE = "ok", "missing", "mismatch", "note"


def read(relative):
    return (ROOT / relative).read_text()


def first(pattern, text, what):
    found = re.search(pattern, text, re.M)
    if not found:
        raise SystemExit(f"tools-check: cannot find {what}")
    return found[1]


def parse_pins():
    """Every pinned version, read from the file that records it."""
    ci_actions = read(".github/workflows/ci-actions.yml")
    xcode = read(".github/actions/setup-app-build/action.yml")
    return {
        "rust": make_value("VCS_RUST"),
        "cargo-about": make_value("CARGO_ABOUT_VERSION"),
        "cargo-nextest": make_value("VCS_NEXTEST_VERSION"),
        "shellcheck": first(r"^\s*SHELLCHECK_VERSION:\s*(\S+)", ci_actions,
                            "SHELLCHECK_VERSION in ci-actions.yml"),
        "jactionlint": first(r"^\s*JACTIONLINT_VERSION:\s*(\S+)", ci_actions,
                             "JACTIONLINT_VERSION in ci-actions.yml"),
        "xcode": first(r"^\s*xcode-version:\s*[\"']?([\d.]+)", xcode,
                       "xcode-version in setup-app-build"),
    }


def numbers(version):
    return tuple(int(part) for part in version.split("."))


def run(command):
    """The command's stdout, or None when it is missing or fails."""
    try:
        result = subprocess.run(command, capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.SubprocessError):
        return None
    return result.stdout if result.returncode == 0 else None


def version_in(text, pattern=r"(\d+\.\d+(?:\.\d+)?)"):
    found = re.search(pattern, text or "")
    return found[1] if found else None


def compare(name, local, pinned, hint, newer_is_note=False):
    """A (status, line) pair for a tool at `local` against the version `pinned`."""
    if local is None:
        return MISSING, f"{name}: not found; {hint}"
    # A pin of `27.1` (a two-part version, as Xcode's) is met by any `27.1.x`.
    same = local == pinned or local.startswith(pinned + ".")
    if same:
        return OK, f"{name} {local}"
    if newer_is_note and numbers(local) > numbers(pinned):
        return NOTE, f"{name} {local} is newer than the pinned {pinned}, which is fine"
    return MISMATCH, f"{name}: local {local}, pinned {pinned}; {hint}"


def check_rust(pin):
    if not shutil.which("rustup"):
        return [(MISSING, f"rust: rustup not found; install rustup, then "
                          f"`rustup toolchain install {pin} --component rustfmt,clippy`")]
    # The vcs targets run `rustup which --toolchain $(VCS_RUST) cargo`; ask the same.
    cargo = run(["rustup", "which", "--toolchain", pin, "cargo"])
    if cargo is None:
        return [(MISSING, f"rust {pin}: toolchain not installed; "
                          f"rustup toolchain install {pin} --component rustfmt,clippy")]
    rows = [(OK, f"rust {pin}")]
    for tool in ("cargo-fmt", "cargo-clippy"):
        if run(["rustup", "which", "--toolchain", pin, tool]) is None:
            rows.append((MISSING, f"rust {pin}: {tool} component missing; "
                                  f"rustup component add rustfmt clippy --toolchain {pin}"))
    return rows


def check_xcode(pin):
    if not shutil.which("xcodebuild"):
        return [(MISSING, f"xcode: xcodebuild not found; install Xcode {pin}")]
    local = version_in(run(["xcodebuild", "-version"]), r"Xcode (\d+(?:\.\d+)*)")
    if local is None:
        return [(MISSING, f"xcode: xcodebuild gave no version (xcode-select?); install Xcode {pin}")]
    return [compare("xcode", local, pin, f"install Xcode {pin}", newer_is_note=True)]


def check_cargo_about(pin):
    """cargo-about, which `make notices` runs (#714): Homebrew's or cargo's, at the pinned version."""
    hint = f"cargo install --locked --features cli cargo-about@{pin} (or brew install cargo-about)"
    if not shutil.which("cargo-about"):
        return [(MISSING, f"cargo-about: not found; {hint}")]
    local = version_in(run(["cargo-about", "--version"]), r"(\d+\.\d+\.\d+)")
    return [compare("cargo-about", local, pin, hint)]


def check_cargo_nextest(pin):
    """cargo-nextest, which `make vcs-test` runs when it is there and does without (`cargo test`,
    slower) when it is not: so a missing or other version is a note, never a failure."""
    hint = f"cargo install --locked cargo-nextest@{pin}"
    local = version_in(run(["cargo", "nextest", "--version"]), r"cargo-nextest (\d+\.\d+\.\d+)")
    if local is None:
        return [(NOTE, f"cargo-nextest: not found, so vcs-test runs cargo test (slower); {hint}")]
    status, line = compare("cargo-nextest", local, pin, hint, newer_is_note=True)
    return [(NOTE if status == MISMATCH else status, line)]


def check_simple(name, pin, command):
    if not shutil.which(command[0]):
        return [(MISSING, f"{name}: not found; install {name} {pin}")]
    local = version_in(run(command), r"(\d+\.\d+\.\d+)")
    return [compare(name, local, pin, f"install {name} {pin}")]


def main():
    pins = parse_pins()
    rows = []
    rows += check_rust(pins["rust"])
    rows += check_cargo_about(pins["cargo-about"])
    rows += check_cargo_nextest(pins["cargo-nextest"])
    rows += check_simple("shellcheck", pins["shellcheck"], ["shellcheck", "--version"])
    rows += check_simple("jactionlint", pins["jactionlint"], ["jactionlint", "--version"])
    rows += check_xcode(pins["xcode"])
    rows += [(OK, "xcodegen") if shutil.which("xcodegen")
             else (MISSING, "xcodegen: not found; install xcodegen (brew install xcodegen)")]
    for status, line in rows:
        print(f"{status:<8} {line}")
    return 1 if any(status in (MISSING, MISMATCH) for status, _ in rows) else 0


if __name__ == "__main__":
    sys.exit(main())
