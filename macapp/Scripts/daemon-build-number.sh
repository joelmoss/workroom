#!/bin/bash
#
# Prints the build number (`WORKROOMD_BUILD`) a Debug app build stamps its daemon with. Daemons are
# ordered by it: none hands off to a lower one, and the app pushes none over a higher one on a host.
# build-daemon.sh calls this for Debug builds alone. Release, Nightly and the standalone archives
# take HEAD's commit time, in vcs/crates/workroomd/build.rs.
#
# This is HEAD's commit time too, unless what the app gives a host is committed and the same as at
# the last build, which then keeps its number, and cargo its binaries. Two things make that safe. A
# changed daemon is numbered exactly as build.rs would number it. And a number is kept only while it
# is above every other build's made here: after a daemon change is built and then left (a reset, a
# branch switch), the daemon running it would refuse a lower number, so the next commit raises it.
#
# Usage: daemon-build-number.sh <repository> <record-file>
#   <record-file> holds the last number, what it was for and the highest number of any other build.
#   It belongs in cargo's target directory, beside the binaries it describes, so cleaning one cleans
#   the other.
#
# Prints nothing when git can't say, and build.rs then decides.
set -euo pipefail

repo="$1"
record="$2"

# What the number speaks for: everything the binary is built from (its notices are under vcs/ too,
# and mk/vcs.mk pins the compiler), and the terminfo, shell integration and scripts the app pushes
# beside it, which it doesn't push to a host running a higher number.
inputs=(vcs mk/vcs.mk macapp/Scripts/build-daemon.sh macapp/Resources/ghostty
  macapp/Resources/daemon-bootstrap)

git() { command git --no-optional-locks -C "$repo" "$@"; }

number="$(git log -1 --format=%ct 2>/dev/null)" || exit 0
[ -n "$number" ] || exit 0

# An edit not yet committed has no name to recognise it by, so it always takes HEAD's time, and so
# does the commit that follows.
built=uncommitted
if changes="$(git status --porcelain -- "${inputs[@]}" 2>/dev/null)" && [ -z "$changes" ]; then
  built="$(git ls-tree HEAD -- "${inputs[@]}" | git hash-object --stdin)"
fi

last_number=0
last_built=
others=0
if [ -f "$record" ]; then read -r last_number last_built others <"$record" || true; fi
case "$last_number" in '' | *[!0-9]*) last_number=0 ;; esac
case "$others" in '' | *[!0-9]*) others=0 ;; esac
if [ "$built" = uncommitted ] || [ "$built" != "$last_built" ]; then
  if [ "$last_number" -gt "$others" ]; then others="$last_number"; fi
elif [ "$last_number" -gt "$others" ]; then
  number="$last_number"
fi

mkdir -p "$(dirname "$record")"
echo "$number $built $others" >"$record"
echo "$number"
