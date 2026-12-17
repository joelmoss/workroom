#!/bin/sh
set -eu
if [ "$*" = "--version" ]; then echo 'CodexBar 0.87.0'; exit; fi
[ "$*" = "dashboard --no-cost" ] || exit 64
now=$(/bin/date -u +%FT%TZ)
soon=$(/bin/date -u -v+20S +%FT%TZ)
later=$(/bin/date -u -v+3d +%FT%TZ)
/bin/cat <<EOF
{"schemaVersion":1,"generatedAt":"$now","host":{},"providers":[
  {"id":"claude","name":"Claude","enabled":true,"windows":[
    {"kind":"weekly","usedPercent":32,"resetAt":"$later"}]},
  {"id":"codex","name":"Codex","enabled":true,"updatedAt":"$now","windows":[
    {"kind":"session","usedPercent":47,"resetAt":"$soon"},
    {"kind":"weekly","usedPercent":63,"resetAt":"$later"}]}]}
EOF
