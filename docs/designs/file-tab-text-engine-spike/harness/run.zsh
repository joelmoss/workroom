#!/bin/zsh
S=/private/tmp/claude-501/s/086852909381/scratchpad/spike
B=$S/.build/release/EngineSpike
out=$S/results.jsonl; : > $out
for f in swift_1mb.swift nonascii_1mb.swift swift_8mb.swift minified_4mb.js; do
  for arm in tk2 tk1 cetv; do
    for w in wrap nowrap; do
      perl -e 'alarm 240; exec @ARGV' $B $arm $S/fixtures/$f $w >> $out 2>>$S/errors.log
      rc=$?
      [[ $rc -ne 0 ]] && print -r -- "{\"arm\":\"$arm\",\"fixture\":\"$f\",\"wrap\":\"$w\",\"op\":\"EXIT\",\"rc\":$rc}" >> $out
    done
  done
done
for f in swift_1mb.swift swift_8mb.swift; do $B ts $S/fixtures/$f >> $out; done
print done
