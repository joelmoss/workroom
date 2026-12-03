#!/bin/sh
#
# The daemon is workroomd (#525). Fails on the old name, wr-agent (or wr_agent, WR_AGENT,
# WR-AGENT), anywhere in the tracked tree except:
#
# - history that keeps the names of its time: docs/designs/, docs/recently-done.md and the OQ19
#   measurement spike (vcs/scripts/oq19/), and ADR 0057, which records the rename;
# - finding a daemon an older build started, still on agent.sock (kept by #526, ADR 0057), the
#   protocol test that reads older release tags, and the dev scripts that stop and sweep a dev
#   build's daemon from before the rename;
# - a quoted issue title (`- #470: "wr-agent: …"`), which says what the issue says;
# - this file.
#
# Run: sh macapp/Scripts/daemon-name_test.sh. A planted `wr-agent` anywhere else turns it red.
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

# A prefix, not the whole word, so a glob such as `wr-agen[t]` is caught too.
hits="$(git -C "$ROOT" grep --no-color -n -I -E 'wr-agen|wr_agen|WR_AGEN|WR-AGEN' -- . \
  ':!docs/designs' \
  ':!docs/recently-done.md' \
  ':!vcs/scripts/oq19' \
  ':!docs/adr/0057-wr-agent-became-workroomd-and-what-keeps-the-old-name.md' \
  ':!macapp/Scripts/daemon-name_test.sh' \
  ':!macapp/Scripts/daemon-protocol_test.sh' \
  ':!macapp/Scripts/dev-daemons.sh' \
  ':!macapp/Scripts/stop-dev-app.sh' \
  ':!macapp/Scripts/stop-dev-app_test.sh' \
  ':!macapp/Scripts/sweep-dev-orphans.sh' \
  ':!macapp/Scripts/sweep-dev-orphans_test.sh' \
  ':!macapp/WorkroomApp/Core/Terminal/Session/PersistentSessionPaths.swift' \
  ':!macapp/WorkroomApp/Core/Terminal/Session/SessionBackend.swift' |
  grep -v -E '^[^:]+:[0-9]+:- #[0-9]+: "')"

if [ -n "$hits" ]; then
  echo "FAIL: the daemon is workroomd now (#525); the old name is still here:"
  printf '%s\n' "$hits"
  exit 1
fi
echo "daemon-name_test: OK"
