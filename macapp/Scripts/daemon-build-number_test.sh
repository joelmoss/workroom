#!/bin/sh
#
# Dependency-free test for daemon-build-number.sh, in a throwaway repository with set commit times.
# Run: sh macapp/Scripts/daemon-build-number_test.sh   (exits non-zero on any failure).
set -u

DIR="$(cd "$(dirname "$0")" && pwd)"
# A named template, because template-less BSD `mktemp -d` ignores $TMPDIR (see build-daemon_test.sh).
TMP="$(mktemp -d "${TMPDIR:-/tmp}/daemon-build-number_test.XXXXXX")" || exit 1
trap 'rm -rf "$TMP"' EXIT
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.org
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.org

REPO="$TMP/repo"
RECORD="$TMP/target/number"
fails=0

# edit <path> <text>: writes a file, uncommitted.
edit() {
  mkdir -p "$(dirname "$REPO/$1")"
  echo "$2" >"$REPO/$1"
}

# commit <time>: commits everything at that time.
commit() {
  git -C "$REPO" add -A
  GIT_AUTHOR_DATE="@$1 +0000" GIT_COMMITTER_DATE="@$1 +0000" git -C "$REPO" commit -qm "$1"
}

# expect <what> <number>
expect() {
  got="$(bash "$DIR/daemon-build-number.sh" "$REPO" "$RECORD")"
  if [ "$got" != "$2" ]; then
    echo "FAIL: $1: got '$got', want '$2'"
    fails=$((fails + 1))
  fi
}

git init -q -b main "$REPO"
edit vcs/daemon.rs one
edit macapp/App.swift one
commit 1000000100
edit macapp/App.swift two
commit 1000000200
expect "the first build takes HEAD's time, whatever that commit changed" 1000000200

edit macapp/App.swift three
commit 1000000300
expect "a commit to the app alone keeps the number" 1000000200
edit macapp/App.swift four
expect "so does an uncommitted edit to the app" 1000000200
commit 1000000400

# The daemon's own changes, each numbered as build.rs would.
edit vcs/daemon.rs two
expect "an uncommitted daemon edit takes HEAD's time" 1000000400
commit 1000000450
expect "its commit" 1000000450
edit macapp/App.swift "four and a half"
commit 1000000460
edit vcs/new.rs one
expect "a new file alone is a daemon edit too" 1000000460
edit macapp/App.swift "nearly five"
git -C "$REPO" add macapp
GIT_COMMITTER_DATE="@1000000470 +0000" git -C "$REPO" commit -qm app
edit vcs/new.rs two
expect "a second uncommitted edit is not taken for the first" 1000000470
commit 1000000500
expect "the commit of an edit already built raises the number" 1000000500
edit macapp/App.swift five
commit 1000000600
expect "and a later app commit keeps it" 1000000500

# What the app pushes beside the daemon, and the pinned compiler, count as the daemon does.
time=1000000700
for path in mk/vcs.mk macapp/Scripts/build-daemon.sh macapp/Resources/ghostty/terminfo \
  macapp/Resources/daemon-bootstrap/install.sh; do
  edit "$path" changed
  commit "$time"
  expect "a commit to $path raises the number" "$time"
  time=$((time + 100))
done

# A daemon edit that is dropped again: the number never goes below the one the edit was built with,
# or the daemon still running that build would refuse to hand off.
edit macapp/App.swift six
commit 1000001200
edit vcs/daemon.rs dropped
expect "an edit about to be dropped" 1000001200
git -C "$REPO" checkout -q -- vcs/daemon.rs
expect "the dropped edit keeps HEAD's time" 1000001200
# A host given the dropped edit's CLI reads an equal number as nothing to push.
edit macapp/App.swift "six and a half"
commit 1000001220
expect "the next commit of any kind then passes it" 1000001220
edit macapp/App.swift "nearly seven"
commit 1000001240
expect "and that number is kept" 1000001220

# A daemon commit built, then reset away: the number drops with HEAD, as build.rs's would, and must
# not stay below the daemon left running once HEAD passes it.
edit vcs/daemon.rs reset
commit 1000001260
expect "a daemon commit about to be reset" 1000001260
git -C "$REPO" reset -q --hard HEAD~1
expect "the reset goes back with HEAD" 1000001240
# Leaving a second daemon change, built at a lower number, doesn't forget the first.
edit vcs/daemon.rs second
expect "a second edit, built lower" 1000001240
git -C "$REPO" checkout -q -- vcs/daemon.rs
edit macapp/App.swift pulled
commit 1000001250
expect "a commit still older than the reset daemon" 1000001250
edit macapp/App.swift "past the reset"
commit 1000001280
expect "the next commit of any kind passes the daemon left running" 1000001280
edit macapp/App.swift "past it again"
commit 1000001290
expect "and is kept" 1000001280

# Another branch's daemon is another daemon, though its last change is older than the one built.
git -C "$REPO" checkout -q -b other
edit vcs/daemon.rs other
commit 1000001300
expect "the other branch's daemon" 1000001300
git -C "$REPO" checkout -q main
expect "back on a branch with a different daemon goes back with HEAD" 1000001290
edit macapp/App.swift seven
commit 1000001400
expect "its next commit passes the other branch's daemon" 1000001400

rm "$RECORD"
edit macapp/App.swift eight
commit 1000001500
expect "no record (a cleaned target directory) takes HEAD's time" 1000001500
echo "nonsense" >"$RECORD"
expect "an unreadable record takes HEAD's time" 1000001500

REPO="$TMP/none"
mkdir "$REPO"
expect "no repository prints nothing, for build.rs to decide" ""

if [ "$fails" -ne 0 ]; then
  echo "daemon-build-number_test: $fails failure(s)" >&2
  exit 1
fi
echo "daemon-build-number_test: all cases passed"
