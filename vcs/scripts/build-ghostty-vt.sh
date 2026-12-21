#!/bin/bash
#
# Builds `libghostty-vt` — Ghostty's terminal emulator as a standalone C library — for one target,
# and caches the result. workroomd links it to keep a shadow copy of every session's screen, which
# is what lets a reattaching client be repainted instead of arriving at a blank terminal.
#
#   ./build-ghostty-vt.sh [--target <triple>] [--print-prefix]
#   ./build-ghostty-vt.sh --kit
#
# Targets are Zig triples: aarch64-macos, x86_64-macos, x86_64-linux-musl, aarch64-linux-musl.
# Defaults to the host.
#
# --kit builds the app's arm64 GhosttyKit.xcframework instead and prints its path. It needs Xcode's
# Metal toolchain, and macapp/project.yml's preGenCommand runs it.
#
# Only the kit carries patches. ADR 0094 allows ghostty-kit-patches/ for the initial surface size
# and the presented frame's image texture as exceptions to ADR 0061's stock GhosttyKit.
# A changed patch is a different kit at the same sha, so the kit's cache is keyed by the
# patches; the vt library stays stock and its cache is unaffected. Each kit build applies the
# patches with `git apply`, which fails on any drift, and runs ghostty-kit-probe/ before caching the
# result. At an engine upgrade, a patch that no longer applies or a probe that fails means: drop
# inline image support rather than delay the upgrade (ADR 0094).
#
# THE PIN IS THE POINT. The daemon and the app must run the same engine revision, because a snapshot
# written by one and decoded by another is not a supported combination — snapshot format v1 carries
# no binary-compatibility guarantee. libghostty-vt 1.0.0 made its C ABI stable across 1.x, but its
# stability promise leaves the snapshot bytes out ("may change in any release"), and the app's
# ghostty.h has no promise at all. GHOSTTY_SHA below is the single source of truth for both. See
# docs/designs/remote-workrooms.md, Distribution Plan.
set -euo pipefail

# libghostty-vt's vt-1.1.0 tag (2026-12-10), on ghostty main. Prefer a vt-* release tag: each has
# release notes at https://libghostty.tip.ghostty.org/vt/release-notes.html.
GHOSTTY_SHA="58deb5fb9"
GHOSTTY_REPO="https://github.com/ghostty-org/ghostty.git"
# At least build.zig.zon's `minimum_zig_version` at the pinned sha (0.17.0). 0.17.1 because
# 0.17.0's x86_64 Linux compiler crashed ("General protection exception") building this sha for
# x86_64-linux-musl on GitHub's runners, while aarch64 and the Mac built it.
ZIG_VERSION="0.17.1"

target=""
print_prefix=false
kit=false
while [ $# -gt 0 ]; do
  case "$1" in
    --target) target="$2"; shift 2 ;;
    --print-prefix) print_prefix=true; shift ;;
    --kit) kit=true; shift ;;
    *) echo "error: unknown argument '$1'" >&2; exit 1 ;;
  esac
done

# Only the authored patches count, in the order they apply.
PATCH_DIR="$(cd "$(dirname "$0")" && pwd)/ghostty-kit-patches"
if $kit; then
  PATCH_HASH="$(cat "$PATCH_DIR"/*.patch | { shasum -a 256 2>/dev/null || sha256sum; } | cut -c1-8)"
  target="kit-p${PATCH_HASH}"
fi

if [ -z "$target" ]; then
  case "$(uname -s)-$(uname -m)" in
    Darwin-arm64) target="aarch64-macos" ;;
    Darwin-x86_64) target="x86_64-macos" ;;
    Linux-x86_64) target="x86_64-linux-musl" ;;
    Linux-aarch64) target="aarch64-linux-musl" ;;
    *) echo "error: unsupported host $(uname -s)-$(uname -m); pass --target" >&2; exit 1 ;;
  esac
fi

# Cache outside the repo: this is a third-party build artifact keyed by (sha, zig, target), shared
# by every checkout and worktree on the machine, and it must not land in `git status`.
CACHE_ROOT="${WR_GHOSTTY_VT_CACHE:-${HOME}/.cache/workroom/ghostty-vt}"
# The cache is keyed by target triple as well as sha. Sharing one Zig cache across two -Dtarget
# values yields a non-reproducible second binary — a trap exe-scroll's own build script documents.
# And by the Zig version, since both pins above decide what gets built: keyed by sha alone, a
# Zig-only bump found the old archive here and kept linking it.
PREFIX="${CACHE_ROOT}/${GHOSTTY_SHA}-zig${ZIG_VERSION}/${target}"
# Where Zig's per-target build caches go; by default beside the library. A caller whose cache
# root is on a filesystem without working flock moves them elsewhere: lint-linux.sh says why.
ZIG_CACHE_ROOT="${WR_GHOSTTY_VT_ZIG_CACHE:-$CACHE_ROOT}"

if $print_prefix; then
  echo "$PREFIX"
  exit 0
fi

# Already built? The archive plus the header it must ship with is the completeness check; a
# half-populated prefix from an interrupted build would otherwise look done.
KIT="${PREFIX}/GhosttyKit.xcframework"
if $kit && [ -f "${KIT}/Info.plist" ]; then
  echo "GhosttyKit: cached ($GHOSTTY_SHA + patches $PATCH_HASH)" >&2
  echo "$KIT"
  exit 0
fi
if ! $kit && [ -f "${PREFIX}/lib/libghostty-vt.a" ] && [ -f "${PREFIX}/include/ghostty/vt/snapshot.h" ]; then
  echo "libghostty-vt: cached ($target, $GHOSTTY_SHA)" >&2
  echo "$PREFIX"
  exit 0
fi

# Zig via mise when it is available, since that is how the repo pins other toolchains; otherwise a
# `zig` already on PATH, checked for version so a mismatched one fails loudly rather than
# mysteriously several hundred lines into a build.
if command -v mise >/dev/null 2>&1; then
  mise install "zig@${ZIG_VERSION}" >/dev/null 2>&1 || true
  ZIG="mise exec zig@${ZIG_VERSION} -- zig"
elif command -v zig >/dev/null 2>&1; then
  have="$(zig version)"
  if [ "$have" != "$ZIG_VERSION" ]; then
    echo "error: zig $ZIG_VERSION required, found $have. Install mise, or 'zig' $ZIG_VERSION on PATH." >&2
    exit 1
  fi
  ZIG="zig"
else
  echo "error: no zig and no mise. libghostty-vt needs zig $ZIG_VERSION to build." >&2
  exit 1
fi

# Source resolution, in order of preference, so a build never reaches the network when it does not
# have to and never reaches it SILENTLY when it does:
#
#   1. $WR_GHOSTTY_SRC       — an existing checkout, for an air-gapped or vendored build
#   2. vcs/vendor/ghostty    — a submodule or manual checkout inside the repo
#   3. the cache             — already fetched for this sha on this machine
#   4. a clone from upstream — the only path that needs network, and it says so
SRC=""
if [ -n "${WR_GHOSTTY_SRC:-}" ]; then
  [ -d "${WR_GHOSTTY_SRC}/.git" ] || {
    echo "error: WR_GHOSTTY_SRC=${WR_GHOSTTY_SRC} is not a git checkout." >&2
    exit 1
  }
  SRC="$WR_GHOSTTY_SRC"
elif [ -d "$(dirname "$0")/../vendor/ghostty/.git" ]; then
  SRC="$(cd "$(dirname "$0")/../vendor/ghostty" && pwd)"
else
  SRC="${CACHE_ROOT}/src-${GHOSTTY_SHA}"
  if [ ! -d "${SRC}/.git" ]; then
    if ! git ls-remote --exit-code "$GHOSTTY_REPO" HEAD >/dev/null 2>&1; then
      echo "error: libghostty-vt needs ghostty @ ${GHOSTTY_SHA} and cannot reach ${GHOSTTY_REPO}." >&2
      echo "       This is the ONLY network dependency in the build, and only with the" >&2
      echo "       'terminal-state' feature. To build offline, point WR_GHOSTTY_SRC at a checkout," >&2
      echo "       place one at vcs/vendor/ghostty, or set WR_GHOSTTY_VT_PREFIX to a prebuilt" >&2
      echo "       library. See vcs/scripts/build-ghostty-vt.sh." >&2
      exit 1
    fi
    echo "libghostty-vt: fetching ghostty @ ${GHOSTTY_SHA}" >&2
    rm -rf "$SRC"
    mkdir -p "$(dirname "$SRC")"
    # Blobless rather than shallow: a shallow clone cannot check out an arbitrary sha, and a full
    # clone of ghostty is large enough to be worth avoiding.
    git clone --filter=blob:none --no-checkout "$GHOSTTY_REPO" "$SRC" >&2
  fi
fi
# Only the cache is ours to update. A checkout someone pointed us at is theirs: fetching into it
# would mutate a tree they may be working in, and the sha assertion below catches a wrong one
# with a readable message either way.
if ! git -C "$SRC" checkout --quiet "$GHOSTTY_SHA" 2>/dev/null; then
  if [ -n "${WR_GHOSTTY_SRC:-}" ] || [ "$SRC" != "${CACHE_ROOT}/src-${GHOSTTY_SHA}" ]; then
    echo "error: ${SRC} does not contain ghostty ${GHOSTTY_SHA}. Fetch it there first." >&2
    exit 1
  fi
  git -C "$SRC" fetch --filter=blob:none origin >&2
  git -C "$SRC" checkout --quiet "$GHOSTTY_SHA" >&2
fi

# Verify we got what we asked for. A moved branch or a truncated sha that resolved to something
# else would otherwise link a different emulator than the app ships, which is exactly the failure
# the pin exists to prevent.
actual="$(git -C "$SRC" rev-parse --short HEAD)"
if [ "$actual" != "$GHOSTTY_SHA" ]; then
  echo "error: ghostty checkout is $actual, expected $GHOSTTY_SHA." >&2
  exit 1
fi

BUILD_TMP="${PREFIX}.building.$$"
rm -rf "$BUILD_TMP"
KIT_SRC="${PREFIX}.src.$$"
cleanup() {
  rm -rf "$BUILD_TMP"
  # `worktree remove` also drops the entry from $SRC's metadata, which `rm -rf` alone would leave.
  git -C "$SRC" worktree remove --force "$KIT_SRC" >/dev/null 2>&1 || rm -rf "$KIT_SRC"
  git -C "$SRC" worktree prune >/dev/null 2>&1 || true
}
trap cleanup EXIT

if $kit; then
  # Upstream writes the xcframework into the source tree, and the patches edit it, so build in a
  # scratch worktree: $SRC may be a checkout somebody else is working in, and every workroom shares
  # the cache's. The Zig cache runs to a gigabyte and a rebuild only follows a pin or patch change,
  # so that stays scratch too, out of CI's cache.
  mkdir -p "$BUILD_TMP"
  git -C "$SRC" worktree add --quiet --detach "$KIT_SRC" "$GHOSTTY_SHA" >&2
  for patch in "$PATCH_DIR"/*.patch; do
    git -C "$KIT_SRC" apply "$patch" >&2 || {
      echo "error: kit patch $(basename "$patch") does not apply to ghostty ${GHOSTTY_SHA}." >&2
      echo "       ADR 0094: refresh it if that is quick, otherwise drop inline image support" >&2
      echo "       rather than delay the engine upgrade." >&2
      exit 1
    }
  done
  echo "GhosttyKit: building ($GHOSTTY_SHA + patches $PATCH_HASH)" >&2
  # Compiling Ghostty's shaders needs this component, which Xcode 26+ does not install by default.
  xcodebuild -showComponent MetalToolchain 2>/dev/null | grep -q 'Status: installed' \
    || xcodebuild -downloadComponent MetalToolchain >&2
  ( cd "$KIT_SRC" && $ZIG build \
      -Demit-xcframework=true \
      -Demit-macos-app=false \
      -Dxcframework-target=native \
      -Di18n=false \
      -Doptimize=ReleaseFast \
      --cache-dir "${BUILD_TMP}/zig-cache" >&2 )
  # The upgrade gate: never cache a kit whose image access does not work.
  "$(dirname "$0")/ghostty-kit-probe/probe.sh" "${KIT_SRC}/include" "${KIT_SRC}/macos/GhosttyKit.xcframework" >&2 || {
    echo "error: the GhosttyKit image probe failed on ghostty ${GHOSTTY_SHA}. See ADR 0094." >&2
    exit 1
  }
  mv "${KIT_SRC}/macos/GhosttyKit.xcframework" "$BUILD_TMP/"
  rm -rf "${BUILD_TMP}/zig-cache"
else
  echo "libghostty-vt: building ($target, $GHOSTTY_SHA)" >&2
  ( cd "$SRC" && $ZIG build \
      -Demit-lib-vt=true \
      -Doptimize=ReleaseFast \
      -Dtarget="$target" \
      --cache-dir "${ZIG_CACHE_ROOT}/zig-cache-${target}" \
      --prefix "$BUILD_TMP" >&2 )

  if [ ! -f "${BUILD_TMP}/lib/libghostty-vt.a" ]; then
    echo "error: build produced no libghostty-vt.a for $target." >&2
    exit 1
  fi
fi

# Publish atomically, so a concurrent reader never sees a half-written prefix.
rm -rf "$PREFIX"
mkdir -p "$(dirname "$PREFIX")"
mv "$BUILD_TMP" "$PREFIX"

if $kit; then echo "$KIT"; else echo "$PREFIX"; fi
