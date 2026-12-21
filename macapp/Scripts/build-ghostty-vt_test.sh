#!/bin/sh
# Test for build-ghostty-vt.sh's cache against a throwaway cache root. Every `xcodegen generate` runs
# `--kit`, so a kit cache that stops hitting rebuilds Ghostty each time, and one that hits on a
# half-built prefix links nothing. WR_GHOSTTY_SRC points at nothing, so a miss fails there instead of
# fetching or building. Run: sh macapp/Scripts/build-ghostty-vt_test.sh
set -eu

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="$ROOT/vcs/scripts/build-ghostty-vt.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/build-ghostty-vt_test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
WR_GHOSTTY_VT_CACHE="$TMP/cache"
WR_GHOSTTY_SRC="$TMP/no-such-checkout"
export WR_GHOSTTY_VT_CACHE WR_GHOSTTY_SRC

# The kit carries ADR 0094's patch, so its cache is keyed by the patch too; the daemon's vt library
# is stock and keeps its own prefix, so a patch change never rebuilds it.
kit_prefix="$("$SCRIPT" --kit --print-prefix)"
vt_prefix="$("$SCRIPT" --target aarch64-macos --print-prefix)"
case "$kit_prefix" in
  */kit-p????????) ;;
  *) echo "FAIL: the kit prefix '$kit_prefix' is not keyed by its patches." && exit 1 ;;
esac
[ "$(dirname "$kit_prefix")" = "$(dirname "$vt_prefix")" ] || {
  echo "FAIL: the kit '$kit_prefix' and vt '$vt_prefix' prefixes disagree on the engine pin." && exit 1
}
[ "$(basename "$vt_prefix")" = aarch64-macos ] || {
  echo "FAIL: the stock vt prefix '$vt_prefix' moved." && exit 1
}

# A changed patch is a different engine at the same sha: a copy of the script with one patch edited
# must find a different kit prefix and the same vt prefix.
mkdir -p "$TMP/copy"
cp "$SCRIPT" "$TMP/copy/"
cp -R "$ROOT/vcs/scripts/ghostty-kit-patches" "$TMP/copy/"
ls "$TMP/copy/ghostty-kit-patches/"*.patch >/dev/null 2>&1 || {
  echo "FAIL: no kit patches in vcs/scripts/ghostty-kit-patches." && exit 1
}
same="$(bash "$TMP/copy/build-ghostty-vt.sh" --kit --print-prefix)"
[ "$same" = "$kit_prefix" ] || { echo "FAIL: an unchanged copy keyed the kit '$same'." && exit 1; }
for patch in "$TMP/copy/ghostty-kit-patches/"*.patch; do echo "# edited" >>"$patch"; done
changed="$(bash "$TMP/copy/build-ghostty-vt.sh" --kit --print-prefix)"
[ "$changed" != "$kit_prefix" ] || { echo "FAIL: editing a kit patch kept the kit prefix." && exit 1; }
[ "$(bash "$TMP/copy/build-ghostty-vt.sh" --target aarch64-macos --print-prefix)" = "$vt_prefix" ] || {
  echo "FAIL: editing a kit patch moved the stock vt prefix." && exit 1
}

# A kit with no Info.plist is half-built, and the vt library is no kit.
mkdir -p "$kit_prefix/GhosttyKit.xcframework" "$vt_prefix/lib" "$vt_prefix/include/ghostty/vt"
: >"$vt_prefix/lib/libghostty-vt.a"
: >"$vt_prefix/include/ghostty/vt/snapshot.h"
if "$SCRIPT" --kit >"$TMP/out" 2>"$TMP/err"; then
  echo "FAIL: --kit accepted a prefix with no Info.plist:" && cat "$TMP/out"
  exit 1
fi
grep -q 'is not a git checkout' "$TMP/err" || {
  echo "FAIL: --kit stopped for the wrong reason:" && cat "$TMP/err"
  exit 1
}

: >"$kit_prefix/GhosttyKit.xcframework/Info.plist"
got="$("$SCRIPT" --kit 2>"$TMP/err")"
[ "$got" = "$kit_prefix/GhosttyKit.xcframework" ] || {
  echo "FAIL: --kit printed '$got', want the cached xcframework." && cat "$TMP/err"
  exit 1
}
grep -q 'GhosttyKit: cached' "$TMP/err" || {
  echo "FAIL: --kit did not say it used the cache:" && cat "$TMP/err"
  exit 1
}

got="$("$SCRIPT" --target aarch64-macos 2>/dev/null)"
[ "$got" = "$vt_prefix" ] || {
  echo "FAIL: the vt build printed '$got', want its own prefix."
  exit 1
}

# Upgrade gate: a patch that no longer applies stops the kit build before Zig runs, naming the
# ADR's rule. The builder checks out the pin before making its scratch worktree. Give it a
# disposable clone that borrows the local objects, never the developer's working tree or index.
real_src="${WR_GHOSTTY_TEST_SRC:-$HOME/.cache/workroom/ghostty-vt/src-$(sed -n 's/^GHOSTTY_SHA="\(.*\)"$/\1/p' "$SCRIPT")}"
if [ -d "$real_src/.git" ] && { command -v mise || command -v zig; } >/dev/null 2>&1; then
  rm -rf "$TMP/copy/ghostty-kit-patches"
  cp -R "$ROOT/vcs/scripts/ghostty-kit-patches" "$TMP/copy/"
  printf '%s\n' '--- a/no-such-file' '+++ b/no-such-file' '@@ -1 +1 @@' '-a' '+b' \
    >"$TMP/copy/ghostty-kit-patches/zz-stale.patch"
  git clone --quiet --shared --no-checkout -- "$real_src" "$TMP/engine"
  if WR_GHOSTTY_SRC="$TMP/engine" bash "$TMP/copy/build-ghostty-vt.sh" --kit >"$TMP/out" 2>"$TMP/err"; then
    echo "FAIL: --kit built with a patch that does not apply." && exit 1
  fi
  { grep -q 'zz-stale.patch does not apply' "$TMP/err" && grep -q 'ADR 0094' "$TMP/err"; } || {
    echo "FAIL: a stale patch stopped the kit for the wrong reason:" && cat "$TMP/err" && exit 1
  }
  ! grep -q 'GhosttyKit: building' "$TMP/err" || { echo "FAIL: Zig ran before the patch check." && exit 1; }
else
  echo "build-ghostty-vt_test: skipped the stale-patch case (no ghostty checkout at $real_src)"
fi

echo "build-ghostty-vt_test: all cases passed"
