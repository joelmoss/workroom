#!/bin/sh
#
# Dependency-free test for build-daemon.sh's architecture handling. No bats — just sh, cargo and
# lipo. Run: sh macapp/Scripts/build-daemon_test.sh   (exits non-zero on any mismatch).
#
# Why this exists: the bug it guards against already shipped once. `ARCHS` is a SPACE-SEPARATED
# LIST, the Go CLI's build-helper.sh (gone with #681) matched it as a single token, and 23 betas
# went out with an arm64-only CLI inside a fat .app — announced by nothing louder than a `warn:` in
# the build log. The app has been arm64 only since ADR 0061, so no build passes a list of two any
# more and the two-slice cases are gone: the `lipo` join of two slices is no longer tested. The
# unknown and blank ARCHS cases below still fail a copy that matches the list as one token, whether
# it quotes the loop or `case`s the whole string with an arm64 fallback (checked 2026-12-12).
#
# It also holds the bundle to one binary (no release ships two, ADR 0078): `Contents/Resources/
# workroom` and its Linux builds, with the daemon's former files gone from a bundle an earlier
# build made, and the binary stamped with the app's version and channel as the Go CLI was.
set -u

DIR="$(cd "$(dirname "$0")" && pwd)"
# Overridable so the suite can be pointed at a modified copy, to confirm these cases actually FAIL
# against single-token ARCHS logic rather than passing vacuously.
HELPER="${BUILD_DAEMON:-${DIR}/build-daemon.sh}"
fails=0

# BUILD_DAEMON_TEST_DEBUG_ONLY=1 leaves out the one case that builds Release (release_linux): the
# `release` profile's thin LTO and single codegen unit make each of its three builds of the crate
# about six times a Debug build's (40s against 7s on an M5 Pro, 2026-12-12). CI's pull requests
# set it; master pushes, the Nightly and every release run the whole suite. The Release refusal
# case still runs, since it refuses before building anything.
DEBUG_ONLY="${BUILD_DAEMON_TEST_DEBUG_ONLY:-0}"

command -v cargo >/dev/null 2>&1 || { echo "build-daemon_test: SKIP (cargo not on PATH)"; exit 0; }
command -v lipo >/dev/null 2>&1 || { echo "build-daemon_test: SKIP (lipo not on PATH)"; exit 0; }

# build-daemon.sh builds on mk/vcs.mk's VCS_RUST unless told otherwise (#714).
TOOLCHAIN="${WORKROOMD_RUST_TOOLCHAIN:-$(awk '$1 == "VCS_RUST" && $2 == ":=" {print $3}' "$DIR/../../mk/vcs.mk")}"

# Every configuration builds the Linux daemons (#227), so every case needs cargo-zigbuild and both
# musl targets.
LINUX=1
command -v cargo-zigbuild >/dev/null 2>&1 || LINUX=0
for t in aarch64-unknown-linux-musl x86_64-unknown-linux-musl; do
  command -v rustup >/dev/null 2>&1 \
    && rustup target list --installed --toolchain "$TOOLCHAIN" 2>/dev/null | grep -qx "$t" \
    || LINUX=0
done
[ "$LINUX" -eq 1 ] || { echo "build-daemon_test: SKIP (cargo-zigbuild or musl targets not installed)"; exit 0; }

# Template-less `mktemp -d` is not $TMPDIR-aware on macOS (BSD mktemp asks
# confstr(_CS_DARWIN_USER_TEMP_DIR)), which makes the suite unrunnable in a sandbox that only
# grants $TMPDIR. Naming the template honours $TMPDIR on both BSD and GNU mktemp.
WORK="$(mktemp -d "${TMPDIR:-/tmp}/build-daemon_test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# The real crate, but its own CARGO_TARGET_DIR, kept apart from cargo's default so the test neither
# pollutes nor is polluted by the developer's build tree. The daemon includes the VCS backends, so
# the first build is a full Cargo build.
#
# CI restores only Cargo's intermediates (CARGO_BUILD_BUILD_DIR), so the script has to produce the
# binaries in BUILD_DAEMON_TEST_TARGET_DIR even on a cache hit. Locally the target directory defaults
# to one under vcs/target, which cargo owns and git ignores. It must not be
# `vcs/target` ITSELF: build-daemon.sh copying from that default path instead of CARGO_TARGET_DIR
# is a bug this test catches only while the two differ.
REPO="$(cd "$DIR/../.." && pwd)"
export CARGO_TARGET_DIR="${BUILD_DAEMON_TEST_TARGET_DIR:-$REPO/vcs/target/build-daemon-test}"

# run_daemon <case-name> <ARCHS value> [CONFIGURATION] -> sets $OUT to the built helper path, $RC to
# the exit code. CONFIGURATION defaults to unset, which the script treats as Debug.
run_daemon() {
  case_name="$1"
  archs="$2"
  dest="$WORK/out-$case_name"
  mkdir -p "$dest/MacOS" "$dest/Resources"
  OUT="$dest/Resources/workroom"
  SRCROOT="$REPO/macapp" \
  TARGET_BUILD_DIR="$dest" \
  EXECUTABLE_FOLDER_PATH="MacOS" \
  UNLOCALIZED_RESOURCES_FOLDER_PATH="Resources" \
  DERIVED_FILE_DIR="$dest/intermediates" \
  CONFIGURATION="${3:-}" \
  ARCHS="$archs" \
  MARKETING_VERSION="$TEST_VERSION" \
  WORKROOM_RELEASE_CHANNEL=nightly \
    sh "$HELPER" ${HELPER_ARG:+"$HELPER_ARG"} >"$dest/log" 2>&1
  RC=$?
  # Surface Cargo's rebuilds and per-target times on green CI runs too. A cache hit alone
  # doesn't tell us whether Cargo actually reused the workspace.
  if [ -n "${CI:-}" ] && [ "$RC" -eq 0 ]; then
    grep -E '^[[:space:]]+(Compiling |Finished `)' "$dest/log" | sed "s/^/$case_name: /"
  fi
}

# Every case builds with the same version and channel, so they share one build of each target. The
# `--ahead` cases are the exception: they need something to compile.
TEST_VERSION="0.0.0-build-daemon-test"
HELPER_ARG=""

# expect_one_binary <case-name>: the bundle holds the one `workroom` and its two Linux builds, and
# nothing of the daemon's former names (ADR 0078).
expect_one_binary() {
  bundle="$WORK/out-$1"
  for former in MacOS/workroomd Resources/workroomd-linux-aarch64 Resources/workroomd-linux-x86_64; do
    if [ -e "$bundle/$former" ]; then
      echo "FAIL: $1: the bundle still holds $former"
      fails=$((fails + 1))
    fi
  done
  got="$(cd "$bundle" && find MacOS Resources -mindepth 1 | sort | tr '\n' ' ')"
  case "$got" in
    "Resources/workroom Resources/workroom-linux-aarch64 Resources/workroom-linux-x86_64 ") ;;
    *)
      echo "FAIL: $1: the bundle holds '$got', want only Resources/workroom and its Linux builds"
      fails=$((fails + 1))
      ;;
  esac
}

# expect_archs <case-name> <ARCHS value> <space-separated wanted archs>
expect_archs() {
  run_daemon "$1" "$2"
  if [ "$RC" -ne 0 ]; then
    echo "FAIL: ARCHS='$2' exited $RC, want 0. Log:"
    sed 's/^/    /' "$WORK/out-$1/log"
    fails=$((fails + 1))
    return
  fi
  got="$(lipo -archs "$OUT" 2>/dev/null)"
  for want in $3; do
    case " $got " in
      *" $want "*) ;;
      *)
        echo "FAIL: ARCHS='$2' produced '$got', missing '$want'"
        fails=$((fails + 1))
        ;;
    esac
  done
  # A stranded per-arch slice inside Contents/Resources would be an unsigned Mach-O sealed into the
  # shipped app signature by a later single-arch build.
  if ls "$(dirname "$OUT")"/workroom-slice-* >/dev/null 2>&1; then
    echo "FAIL: ARCHS='$2' left workroom-slice-* inside Resources"
    fails=$((fails + 1))
  fi
  # The binary must actually answer, or the app's health probe reports it unhealthy.
  # Only meaningful when a slice for this machine's arch is present.
  if [ "$(lipo -archs "$OUT" 2>/dev/null | tr ' ' '\n' | grep -cx "$(uname -m)")" -gt 0 ]; then
    if ! "$OUT" protocol 2>/dev/null | grep -q '^protocol '; then
      echo "FAIL: ARCHS='$2' built a binary that does not answer 'protocol'"
      fails=$((fails + 1))
    fi
    # The shipped daemon MUST keep a shadow copy of each session's screen. Without it every
    # session still works and every reattach comes back blank — a pane with no prompt after the
    # app is quit and relaunched, which is exactly how it was found, in the GUI, by hand.
    if ! "$OUT" protocol 2>/dev/null | grep -q '^terminal-state yes$'; then
      echo "FAIL: ARCHS='$2' built a daemon that cannot repaint a reattaching client"
      fails=$((fails + 1))
    fi
    # The app's CLI reports the app's version and channel, as build-helper.sh stamped the Go one:
    # `update` and `version` read them. A throwaway config, so no real one is read.
    stamped="$(WORKROOM_CONFIG="$WORK/config.json" "$OUT" version --json 2>&1)"
    case "$stamped" in
      *"\"version\":\"$TEST_VERSION\""*"\"channel\":\"nightly\""* \
        | *"\"channel\":\"nightly\""*"\"version\":\"$TEST_VERSION\""*) ;;
      *)
        echo "FAIL: ARCHS='$2' built a CLI not stamped with $TEST_VERSION and nightly: $stamped"
        fails=$((fails + 1))
        ;;
    esac
  fi
  expect_notices "ARCHS='$2'" "$OUT"
}

# expect_notices <label> <binary>: the binary carries its third-party notices (#714), which a
# remote host gets no other copy of. main.rs keeps them from being optimised away.
expect_notices() {
  if ! grep -q 'Third-party software notices' "$2" 2>/dev/null \
    || ! grep -q 'Rust crates under MIT: ' "$2" 2>/dev/null; then
    echo "FAIL: $1: $(basename "$2") does not carry its third-party notices"
    fails=$((fails + 1))
  fi
}

# expect_failure <case-name> <ARCHS value> <substring the error must contain>
expect_failure() {
  run_daemon "$1" "$2"
  if [ "$RC" -eq 0 ]; then
    echo "FAIL: ARCHS='$2' succeeded, want non-zero exit"
    fails=$((fails + 1))
    return
  fi
  if ! grep -q "$3" "$WORK/out-$1/log"; then
    echo "FAIL: ARCHS='$2' error did not mention '$3'. Log:"
    sed 's/^/    /' "$WORK/out-$1/log"
    fails=$((fails + 1))
  fi
}

HOST_ARCH="$(uname -m)"
expect_archs host "$HOST_ARCH" "$HOST_ARCH"

# A rebuild renames a new binary into place and never writes into the old one. A running daemon
# executes that file, and macOS SIGKILLs a process whose signed binary changes under it, so writing
# in place ended every Dev session on each rebuild, and any hand-off with them (#230).
#
# A hard link keeps hold of the file a running daemon would be executing. Its inode, not the path, is
# what must stay untouched: `codesign --force` leaves a new inode at the path either way.
ln "$OUT" "$WORK/running-daemon"
before="$(stat -f %m "$WORK/running-daemon")"
sleep 1
run_daemon host "$HOST_ARCH"
after="$(stat -f %m "$WORK/running-daemon")"
if [ "$RC" -ne 0 ] || [ "$before" != "$after" ]; then
  echo "FAIL: a rebuild wrote into the binary a running daemon executes (mtime $before -> $after, exit $RC)"
  fails=$((fails + 1))
fi
if [ -e "$(dirname "$OUT")/.workroom-staged" ]; then
  echo "FAIL: a rebuild left .workroom-staged inside Resources"
  fails=$((fails + 1))
fi
rm -f "$WORK/running-daemon"

# A bundle an earlier build made, with the daemon in Contents/MacOS and the Linux builds under their
# former names (#681), comes out with the one binary only.
for former in MacOS/workroomd MacOS/.workroomd-staged Resources/workroomd-linux-aarch64 \
  Resources/workroomd-linux-x86_64; do
  cp "$OUT" "$WORK/out-host/$former"
done
run_daemon host "$HOST_ARCH"
if [ "$RC" -ne 0 ]; then
  echo "FAIL: a rebuild over the former layout exited $RC. Log:"
  sed 's/^/    /' "$WORK/out-host/log"
  fails=$((fails + 1))
fi
expect_one_binary host

# An unknown arch must be a hard error, not a silent fallback to the host — that fallback is
# precisely how the arm64-only CLI shipped.
expect_failure unknown_arch "arm64 ppc64" "unsupported arch"

# A shipped build is built by the pinned Rust its notices describe (#714): a Release told to use
# another toolchain refuses before building anything.
saved_toolchain="${WORKROOMD_RUST_TOOLCHAIN-}"
export WORKROOMD_RUST_TOOLCHAIN=no-such-toolchain
run_daemon other_rust "$HOST_ARCH" Release
if [ -n "$saved_toolchain" ]; then
  WORKROOMD_RUST_TOOLCHAIN="$saved_toolchain"
else
  unset WORKROOMD_RUST_TOOLCHAIN
fi
if [ "$RC" -eq 0 ] || ! grep -q "VCS_RUST" "$WORK/out-other_rust/log"; then
  echo "FAIL: a Release build on another toolchain did not refuse (exit $RC). Log:"
  sed 's/^/    /' "$WORK/out-other_rust/log"
  fails=$((fails + 1))
fi
# Whitespace-only ARCHS survives `${ARCHS:-...}` (it is set and non-empty) and yields no
# iterations; that must be a readable error, not a bash "unbound variable" death.
expect_failure blank_archs "   " "no architectures"

# expect_linux_daemons <case-name>: both ELFs present, static, and the right arch.
expect_linux_daemons() {
  if [ "$RC" -ne 0 ]; then
    echo "FAIL: $1 exited $RC, want 0. Log:"
    sed 's/^/    /' "$WORK/out-$1/log"
    fails=$((fails + 1))
    return
  fi
  for pair in "aarch64:ARM aarch64" "x86_64:x86-64"; do
    arch="${pair%%:*}"
    want="${pair#*:}"
    desc="$(file -b "$WORK/out-$1/Resources/workroom-linux-$arch" 2>/dev/null)"
    case "$desc" in
      *"ELF 64-bit"*"$want"*"statically linked"*) ;;
      *)
        echo "FAIL: $1: workroom-linux-$arch is not a static $want ELF: '${desc:-missing}'"
        fails=$((fails + 1))
        ;;
    esac
    expect_notices "$1" "$WORK/out-$1/Resources/workroom-linux-$arch"
  done
  expect_one_binary "$1"
}

# Every build ships a static Linux daemon for EVERY Linux arch, whatever ARCHS says: the remote box's
# arch has nothing to do with the Mac's. Debug included, since every build offers remote workrooms;
# its stale file must come back as a real daemon. The Linux CI job runs `protocol` on the ELFs, which
# this Mac cannot.
mkdir -p "$WORK/out-debug_linux/Resources"
: >"$WORK/out-debug_linux/Resources/workroom-linux-aarch64"
run_daemon debug_linux "$HOST_ARCH"
expect_linux_daemons debug_linux

# A PR's test host can start from the full bundle cached on master. Only its native daemon
# should remain, and the same setting must never strip the Linux builds from Release.
WORKROOM_PR_TEST_HOST=YES run_daemon debug_linux "$HOST_ARCH" Debug
if [ "$RC" -ne 0 ] || ! "$OUT" protocol >/dev/null \
  || [ "$(ls "$WORK/out-debug_linux/Resources")" != workroom ]; then
  echo "FAIL: the PR test host should bundle only a working Mac daemon (exit $RC)"
  fails=$((fails + 1))
fi

# `--ahead`, which the WorkroomDaemon target runs beside the app's Swift, compiles everything the
# app's phase then bundles, and bundles nothing itself. A new version is what makes cargo compile,
# and binaries older than the sources are what make `--ahead` ask it to.
unset WORKROOM_PR_TEST_HOST
saved_version="$TEST_VERSION"
TEST_VERSION="$TEST_VERSION-ahead"
for t in aarch64-apple-darwin aarch64-unknown-linux-musl x86_64-unknown-linux-musl; do
  touch -t 200001010000 "$CARGO_TARGET_DIR/$t/app-debug/workroom"
done
HELPER_ARG=--ahead
run_daemon ahead "$HOST_ARCH"
if [ "$RC" -ne 0 ] || ! grep -q 'Compiling workroom ' "$WORK/out-ahead/log" \
  || [ -n "$(find "$WORK/out-ahead/MacOS" "$WORK/out-ahead/Resources" -mindepth 1)" ]; then
  echo "FAIL: --ahead should compile the daemon and leave the bundle alone (exit $RC). Log:"
  sed 's/^/    /' "$WORK/out-ahead/log"
  fails=$((fails + 1))
fi
HELPER_ARG=""
run_daemon ahead "$HOST_ARCH"
if grep -q 'Compiling workroom ' "$WORK/out-ahead/log"; then
  echo "FAIL: the app's phase compiled the daemon again after --ahead"
  fails=$((fails + 1))
fi
expect_linux_daemons ahead
# Nothing to compile: it stops before cargo. A shipped build: it does nothing at all.
HELPER_ARG=--ahead
run_daemon ahead "$HOST_ARCH"
if [ "$RC" -ne 0 ] || ! grep -q 'nothing to compile ahead' "$WORK/out-ahead/log" \
  || grep -q '^Building workroom' "$WORK/out-ahead/log"; then
  echo "FAIL: --ahead should stop when the daemon is newer than its sources (exit $RC)"
  fails=$((fails + 1))
fi
run_daemon ahead_release "$HOST_ARCH" Release
if [ "$RC" -ne 0 ] || [ -s "$WORK/out-ahead_release/log" ]; then
  echo "FAIL: --ahead should do nothing for Release (exit $RC)"
  fails=$((fails + 1))
fi
HELPER_ARG=""
TEST_VERSION="$saved_version"

# The `release` profile: the Mac slice and both Linux builds compile again, under LTO.
if [ "$DEBUG_ONLY" = 1 ]; then
  echo "build-daemon_test: Debug cases only (BUILD_DAEMON_TEST_DEBUG_ONLY=1): release_linux did not run"
else
  WORKROOM_PR_TEST_HOST=YES run_daemon release_linux "$HOST_ARCH" Release
  expect_linux_daemons release_linux
fi

if [ "$fails" -eq 0 ]; then
  echo "build-daemon_test: OK"
  exit 0
fi
echo "build-daemon_test: $fails failure(s)"
exit 1
