#!/bin/sh
set -eu
if [ "$*" = "--version" ]; then echo 'CodexBar 0.87.0'; exit; fi
[ "$*" = "dashboard --no-cost --identity full" ] || exit 64
now=$(/bin/date -u +%FT%TZ)
soon=$(/bin/date -u -v+20S +%FT%TZ)
session=$(/bin/date -u -v+3H +%FT%TZ)
later=$(/bin/date -u -v+3d +%FT%TZ)
case "${WR_DASHBOARD_FIXTURE:-reset}" in
  long)
    echo "{\"schemaVersion\":1,\"generatedAt\":\"$now\",\"host\":{},\"providers\":["
    echo '{"id":"other","name":"Other","enabled":true,"windows":['
    echo '{"kind":"first","usedPercent":10},'
    for n in 1 2 3 4 5 6 7 8 9 10 11 12; do
      echo "{\"kind\":\"model-$n\",\"usedPercent\":$n},"
    done
    echo '{"kind":"last","usedPercent":20}]}]}'
    exit
    ;;
  overflow)
    echo "{\"schemaVersion\":1,\"generatedAt\":\"$now\",\"host\":{},\"providers\":["
    for provider in Codex Claude; do
      id=$(echo "$provider" | /usr/bin/tr '[:upper:]' '[:lower:]')
      echo "{\"id\":\"$id\",\"name\":\"$provider\",\"enabled\":true,\"accounts\":["
      for n in 1 2 3 4 5 6 7 8 9 10; do
        if [ "$n" != 1 ]; then echo ','; fi
        /bin/cat <<EOF
        {"id":"slot-$n","active":false,"label":"private@example.org","updatedAt":"$now",
         "windows":[{"kind":"session","usedPercent":$n,"resetAt":"$session"},
                    {"kind":"weekly","usedPercent":40,"resetAt":"$later"}]}
EOF
      done
      echo ']},'
    done
    echo '{"id":"other","name":"Other","enabled":true,"windows":[{"kind":"daily","usedPercent":77}]}]}'
    exit
    ;;
  preferences)
    /bin/cat <<EOF
{"schemaVersion":1,"generatedAt":"$now","host":{"usageBarsShowUsed":true},"providers":[
  {"id":"codex","name":"Codex","enabled":true,"display":{"sortKey":0},"accounts":[
    {"id":"codex-managed:00000000-0000-4000-8000-000000000001","active":true,
     "label":"private@example.org","updatedAt":"$now",
     "windows":[{"kind":"session","usedPercent":17,"resetAt":"$session"}]},
    {"id":"codex-managed:00000000-0000-4000-8000-000000000002","active":false,
     "label":"private@example.org","updatedAt":"$now",
     "windows":[{"kind":"session","usedPercent":42,"resetAt":"$session"}]},
    {"id":"codex-managed:00000000-0000-4000-8000-000000000003","active":false,
     "label":"private@example.org","updatedAt":"$now",
     "windows":[{"kind":"session","usedPercent":63,"resetAt":"$session"}]}]},
  {"id":"claude","name":"Claude","enabled":true,"display":{"sortKey":1},
   "windows":[{"kind":"weekly","usedPercent":31,"resetAt":"$later"}]}]}
EOF
    exit
    ;;
  details)
    stale=$(/bin/date -u -v-20M +%FT%TZ)
    expired=$(/bin/date -u -v-25H +%FT%TZ)
    /bin/cat <<EOF
{"schemaVersion":1,"generatedAt":"$now","host":{},"providers":[
  {"id":"codex","name":"Codex","enabled":true,"warnings":["model-breakdown-unavailable"],
   "accounts":[
     {"id":"codex-managed:1","active":true,"updatedAt":"$stale","label":"private@example.org",
      "identity":{"accountEmail":"private@example.org","plan":"Pro"},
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
  profiles|codex-profiles|associations|changed|missing)
    provider=claude
    name=Claude
    selected=claude-swap:1
    if [ "$WR_DASHBOARD_FIXTURE" = codex-profiles ]; then
      provider=codex
      name=Codex
      selected=codex-managed:1
    fi
    /bin/cat <<EOF
{"schemaVersion":1,"generatedAt":"$now","host":{},"providers":[
  {"id":"$provider","name":"$name","enabled":true,"accounts":[
    {"id":"fixture:blue","active":false,"label":"same@example.org","updatedAt":"$now",
     "windows":[{"kind":"session","usedPercent":17,"resetAt":"$session"}]},
    {"id":"fixture:green","active":false,"label":"same@example.org","updatedAt":"$now",
     "windows":[{"kind":"session","usedPercent":58,"resetAt":"$session"}]},
    {"id":"$selected","active":true,"label":"same@example.org",
     "windows":[{"kind":"session","usedPercent":99,"resetAt":"$session"}]}]}]}
EOF
    exit
    ;;
  empty)
    echo "{\"schemaVersion\":1,\"generatedAt\":\"$now\",\"host\":{},\"providers\":[]}"
    exit
    ;;
  mixed)
    saved=$(/bin/date -u -v-440S +%FT%TZ)
    /bin/cat <<EOF
{"schemaVersion":1,"generatedAt":"$now","staleAfterSeconds":180,"host":{"usageBarsShowUsed":false},"providers":[
  {"id":"claude","name":"Claude","enabled":true,"display":{"sortKey":1},
   "accountsError":"private@example.com","accounts":[
     {"id":"claude-swap:1","active":true,"label":"private@example.org","updatedAt":"$now",
      "windows":[{"kind":"session","usedPercent":14,"resetAt":"$session"}]},
     {"id":"claude-swap:2","active":false,"label":"private@example.org","windows":[],
      "error":"private@example.com"},
     {"id":"claude-swap:3","active":false,"updatedAt":"$saved",
      "windows":[{"kind":"weekly","usedPercent":42,"resetAt":"$later"}]}]},
  {"id":"codex","name":"Codex","enabled":true,"display":{"sortKey":0},
   "windows":[{"kind":"weekly","usedPercent":31,"resetAt":"$later"}],"accounts":[
     {"id":"codex-managed:1","active":true,"label":"private@example.org","updatedAt":"$saved",
      "windows":[{"kind":"session","usedPercent":27,"resetAt":"$session"}]},
     {"id":"codex-managed:2","active":false,"label":"private@example.org",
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
