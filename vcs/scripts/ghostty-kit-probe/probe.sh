#!/bin/bash
#
# ADR 0094's upgrade gate for the patched GhosttyKit: builds probe.m against a kit and runs it
# offscreen, with no window, app activation, personal configuration or daemon.
#
#   ./probe.sh <ghostty.h directory> <GhosttyKit.xcframework>
#
# build-ghostty-vt.sh --kit runs this on every kit it builds, before caching it. It checks the
# initial PTY grid and image placement before any resize, then checks that the pane opens the
# full source image of the frame it presents, for
# ordinary Kitty placements, Unicode placeholders and file transmissions, and that the image stays
# available across replacement, resize, scrolling and surface teardown. Exits 0 when all pass.
set -euo pipefail

[ $# -eq 2 ] || { echo "usage: $0 <include dir> <GhosttyKit.xcframework>" >&2; exit 1; }
here="$(cd "$(dirname "$0")" && pwd)"
include="$(cd "$1" && pwd)"
lib="$(cd "$2" && pwd)/macos-arm64/libghostty-internal.a"
resources="$here/../../../macapp/Resources/ghostty"
[ -f "$lib" ] || { echo "error: no $lib." >&2; exit 1; }

scratch="$(mktemp -d "${TMPDIR:-/tmp}/ghostty-kit-probe.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
cd "$scratch"
clang -O2 -fobjc-arc -Wall -Werror -I"$include" "$here/probe.m" "$lib" \
  -lc++ -framework Cocoa -framework Metal -framework MetalKit -framework Carbon \
  -framework CoreText -framework IOKit -framework IOSurface -framework QuartzCore -o probe
mkdir home
printf '%s\n' 'shell-integration = none' 'window-padding-balance = false' 'window-padding-x = 5' \
  'window-padding-y = 7' 'background = 15171b' 'cursor-style-blink = false' >ghostty.conf
HOME="$scratch/home" GHOSTTY_RESOURCES_DIR="$resources" ./probe "$here/fixture.json"
