#!/bin/zsh
S=/private/tmp/claude-501/s/086852909381/scratchpad/spike
B=$S/.build/release/EngineSpike
export PASS4=1 SCROLL_STEPS=1500
out=$S/results4.jsonl; : > $out
for rep in 1 2 3; do
for f in swift_1mb.swift nonascii_1mb.swift swift_8mb.swift; do
  for arm in tk1 cetv; do
    for w in wrap nowrap; do
      perl -e 'alarm 300; exec @ARGV' $B $arm $S/fixtures/$f $w >> $out 2>/dev/null || print -r -- "{\"arm\":\"$arm\",\"fixture\":\"$f\",\"wrap\":\"$w\",\"op\":\"EXIT\"}" >> $out
    done
  done
done
done
print done
