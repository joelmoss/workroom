"""The toolchain pins agree wherever they are written.

Zig, cargo-zigbuild, cargo-about, cargo-nextest and Rust are each pinned once, with copies a bump
has to find: Zig in the install-zig composite and in the libghostty-vt build script, cargo-zigbuild
in its composite, cargo-about in mk/notices.mk and its composite, cargo-nextest in mk/vcs.mk and
its composite, and Rust in mk/vcs.mk (read through
make) and in ci-rust.yml's three install steps. A caller can also
pass a composite another version. Any copy that disagrees fails here rather than on the next run.
"""

import json
import re
import unittest
from pathlib import Path

from makevars import make_value

ROOT = Path(__file__).resolve().parents[2]
ACTIONS = ROOT / ".github" / "actions"
CI_FILES = (sorted((ROOT / ".github" / "workflows").glob("*.yml"))
            + sorted(ACTIONS.glob("*/action.yml")))


def input_default(action, name):
    """The `default:` of one input of a composite action."""
    text = (ACTIONS / action / "action.yml").read_text()
    block = re.search(rf"^  {name}:\n((?:    .*\n)+)", text, re.M)[1]
    return re.search(r'^\s+default: "([^"]+)"$', block, re.M)[1]


def passed_inputs(action, name):
    """Each value a workflow or composite passes the action's input, with the file it is in."""
    for path in CI_FILES:
        lines = path.read_text().splitlines()
        for index, line in enumerate(lines):
            if line.strip().removeprefix("- ") != f"uses: ./.github/actions/{action}":
                continue
            # The step's own keys sit at the indent of `uses:`, its inputs deeper.
            indent = line.index("uses:")
            for following in lines[index + 1:]:
                if following.strip() and len(following) - len(following.lstrip()) < indent:
                    break
                found = re.match(rf"\s+{name}:\s*(.+?)\s*$", following)
                if found:
                    yield path.relative_to(ROOT).as_posix(), found[1].strip("\"'")


def installs_cargo_zigbuild(line):
    """Whether a workflow line installs cargo-zigbuild itself: `cargo install` or `cargo binstall`
    with any flags, `pip install … cargo-zigbuild`, or an installer action's `tool:` list. Step
    names, comments and the call to the composite only name it."""
    text = line.strip()
    if "cargo-zigbuild" not in text or text.startswith("#"):
        return False
    if re.match(r"-?\s*(name:|uses: \./\.github/actions/install-cargo-zigbuild$)", text):
        return False
    installer = r"\b(?:cargo|pip3?|pipx|uv|brew)\s+(?:\S+\s+)*?(?:install|binstall)(?![-\w])"
    return bool(re.search(installer, text) or re.match(r"-?\s*tools?:", text))


class ToolPinTests(unittest.TestCase):
    def test_zig_is_the_version_libghostty_vt_builds_with(self):
        pin = input_default("install-zig", "version")
        engine = (ROOT / "vcs" / "scripts" / "build-ghostty-vt.sh").read_text()
        self.assertEqual(pin, re.search(r'^ZIG_VERSION="([^"]+)"', engine, re.M)[1])
        for where, version in passed_inputs("install-zig", "version"):
            with self.subTest(where=where):
                self.assertEqual(version, pin)

    def test_cargo_zigbuild_is_installed_only_by_its_composite(self):
        pin = input_default("install-cargo-zigbuild", "version")
        self.assertRegex(pin, r"^\d+\.\d+\.\d+$")
        for where, version in passed_inputs("install-cargo-zigbuild", "version"):
            with self.subTest(where=where):
                self.assertEqual(version, pin)
        own = ACTIONS / "install-cargo-zigbuild" / "action.yml"
        others = [(path.relative_to(ROOT).as_posix(), line.strip())
                  for path in CI_FILES if path != own
                  for line in path.read_text().splitlines() if installs_cargo_zigbuild(line)]
        self.assertEqual(others, [], "cargo-zigbuild installed outside install-cargo-zigbuild")

    def test_cargo_about_is_the_version_make_notices_checks_for(self):
        pin = make_value("CARGO_ABOUT_VERSION")
        self.assertRegex(pin, r"^\d+\.\d+\.\d+$")
        self.assertEqual(input_default("install-cargo-about", "version"), pin)
        for where, version in passed_inputs("install-cargo-about", "version"):
            with self.subTest(where=where):
                self.assertEqual(version, pin)

    def test_cargo_nextest_is_the_version_vcs_test_names(self):
        pin = make_value("VCS_NEXTEST_VERSION")
        self.assertRegex(pin, r"^\d+\.\d+\.\d+$")
        self.assertEqual(input_default("install-cargo-nextest", "version"), pin)
        for where, version in passed_inputs("install-cargo-nextest", "version"):
            with self.subTest(where=where):
                self.assertEqual(version, pin)

    def test_the_shipped_daemon_is_built_by_the_rust_its_notices_describe(self):
        # #714: the notices pin the Rust runtime and musl to VCS_RUST, so the daemon the app and
        # the release ship is built by it too, read from mk/vcs.mk rather than written again.
        pin = make_value("VCS_RUST")
        setup = (ACTIONS / "setup-daemon-build" / "action.yml").read_text()
        self.assertIn('toolchain="$(make -s print-VCS_RUST)"', setup)
        self.assertNotIn("--toolchain stable", setup)
        build = (ROOT / "macapp" / "Scripts" / "build-daemon.sh").read_text()
        self.assertIn('$1 == "VCS_RUST"', build)
        self.assertIn('AGENT_TOOLCHAIN="${WORKROOMD_RUST_TOOLCHAIN:-$PINNED_RUST}"', build)
        components = json.loads((ROOT / "third-party" / "components.json").read_text())
        pins = {c["id"]: c["pin"] for c in components["components"] if c["id"] in
                ("rust-std", "musl")}
        self.assertEqual(sorted(pins), ["musl", "rust-std"])
        for cid, entry in pins.items():
            with self.subTest(component=cid):
                self.assertEqual((entry["file"], entry["value"]), ("mk/vcs.mk", pin))

    def test_rust_is_the_toolchain_the_makefile_lints_with(self):
        pin = make_value("VCS_RUST")
        self.assertRegex(pin, r"^\d+\.\d+\.\d+$")
        # Every numbered toolchain a workflow names; `stable` is not a pin.
        version = r"(\d+\.\d+(?:\.\d+)?)"
        pattern = "|".join((
            rf"rustup (?:toolchain install|install|default|run|override set) {version}",
            rf"--toolchain[ =]{version}",
            rf"Install Rust {version}",
            rf"rust-toolchain@{version}",
            rf"toolchain:\s*[\"']?{version}",
            rf"\+{version}\b",
        ))
        found = []
        for path in CI_FILES:
            for match in re.finditer(pattern, path.read_text()):
                found.append((path.relative_to(ROOT).as_posix(),
                              next(group for group in match.groups() if group)))
        self.assertTrue(any(where.endswith("/ci-rust.yml") for where, _ in found),
                        "found no Rust pin in ci-rust.yml")
        for where, version in found:
            with self.subTest(where=where):
                self.assertEqual(version, pin)


if __name__ == "__main__":
    unittest.main()
