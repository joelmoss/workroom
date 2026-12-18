#!/bin/sh
set -eu
if [ "$*" = "--version" ]; then echo 'CodexBar 0.87.0'; exit; fi
[ "$*" = "dashboard --no-cost --identity redacted" ] || exit 64
now=$(/bin/date -u +%FT%TZ)
soon=$(/bin/date -u -v+20S +%FT%TZ)
session=$(/bin/date -u -v+3H +%FT%TZ)
later=$(/bin/date -u -v+3d +%FT%TZ)
case "${WR_DASHBOARD_FIXTURE:-reset}" in
  details)
    stale=$(/bin/date -u -v-10M +%FT%TZ)
    expired=$(/bin/date -u -v-25H +%FT%TZ)
    /bin/cat <<EOF
{"schemaVersion":1,"generatedAt":"$now","host":{},"providers":[
  {"id":"codex","name":"Codex","enabled":true,"warnings":["model-breakdown-unavailable"],
   "accounts":[
     {"id":"codex-managed:1","active":true,"updatedAt":"$stale","label":"Private",
      "identity":{"accountEmail":"redacted@example.org","plan":"Pro"},
      "pace":{"secondary":{"summary":"On pace"}},
      "windows":[{"kind":"session","usedPercent":0,"resetAt":"$session"},
                 {"kind":"weekly","usedPercent":33,"resetAt":"$later"},
                 {"kind":"daily","usedPercent":null}]},
     {"id":"codex-managed:2","active":false,"updatedAt":"$expired",
      "error":"private@example.org","identity":{"accountEmail":"private@example.org"},
      "windows":[{"kind":"weekly","usedPercent":92,"resetAt":"$later"}]}]}]}
EOF
    exit
    ;;
  profiles)
    /bin/cat <<EOF
{"schemaVersion":1,"generatedAt":"$now","host":{},"providers":[
  {"id":"claude","name":"Claude","enabled":true,"accounts":[
    {"id":"fixture:blue","active":false,"label":"Same","updatedAt":"$now",
     "windows":[{"kind":"session","usedPercent":17,"resetAt":"$session"}]},
    {"id":"fixture:green","active":false,"label":"Same","updatedAt":"$now",
     "windows":[{"kind":"session","usedPercent":58,"resetAt":"$session"}]},
    {"id":"claude-swap:1","active":true,"label":"Same",
     "windows":[{"kind":"session","usedPercent":99,"resetAt":"$session"}]}]}]}
EOF
    exit
    ;;
  empty)
    echo "{\"schemaVersion\":1,\"generatedAt\":\"$now\",\"host\":{},\"providers\":[]}"
    exit
    ;;
  mixed)
    /bin/cat <<EOF
{"schemaVersion":1,"generatedAt":"$now","host":{"usageBarsShowUsed":false},"providers":[
  {"id":"claude","name":"Claude","enabled":true,"display":{"sortKey":1},
   "accountsError":"private@example.com","accounts":[
     {"id":"claude-swap:1","active":true,"label":"Private","updatedAt":"$now",
      "windows":[{"kind":"session","usedPercent":14,"resetAt":"$session"}]},
     {"id":"claude-swap:2","active":false,"label":"Private","windows":[],
      "error":"private@example.com"},
     {"id":"claude-swap:3","active":false,
      "windows":[{"kind":"weekly","usedPercent":42,"resetAt":"$later"}]}]},
  {"id":"codex","name":"Codex","enabled":true,"display":{"sortKey":0},
   "windows":[{"kind":"weekly","usedPercent":31,"resetAt":"$later"}],"accounts":[
     {"id":"codex-managed:1","active":true,"label":"Private","updatedAt":"$now",
      "windows":[{"kind":"session","usedPercent":27,"resetAt":"$session"}]},
     {"id":"codex-managed:2","active":false,"label":"Private",
      "windows":[{"kind":"weekly","usedPercent":63,"resetAt":"$later"}]}]},
  {"id":"other","name":"Other","enabled":true,
   "windows":[{"kind":"model-a","idle":true},{"kind":"model-b","idle":true},
     {"kind":"daily","label":"Daily","remainingPercent":39}]}]}
EOF
    exit
    ;;
esac
/bin/cat <<EOF
{"schemaVersion":1,"generatedAt":"$now","host":{},"providers":[
  {"id":"claude","name":"Claude","enabled":true,"windows":[
    {"kind":"weekly","usedPercent":32,"resetAt":"$later"}]},
  {"id":"codex","name":"Codex","enabled":true,"updatedAt":"$now","windows":[
    {"kind":"session","usedPercent":47,"resetAt":"$soon"},
    {"kind":"weekly","usedPercent":63,"resetAt":"$later"}]}]}
EOF
