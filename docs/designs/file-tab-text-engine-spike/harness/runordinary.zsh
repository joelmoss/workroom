#!/bin/zsh
# Pass 5 workload on ordinary files with every long-line change in place:
# lazy text storage, cut at 1,500, the two CodeEditTextView patches and the visible-rect cull.
S=${S:-$PWD}
B=$S/.build/release/EngineSpike
out=$S/results-ordinary-patched.jsonl; : > $out
export LAZY_STORAGE=1 PASS5=1 CAP=1500 SCROLL_STEPS=1500
for rep in 1 2 3; do
  for f in swift_1mb.swift nonascii_1mb.swift swift_8mb.swift; do
    for w in wrap nowrap; do
      perl -e 'alarm 300; exec @ARGV' $B cetv $S/fixtures/$f $w >> $out 2>/dev/null || print -r -- "{\"arm\":\"cetv\",\"fixture\":\"$f\",\"wrap\":\"$w\",\"op\":\"EXIT\"}" >> $out
    done
  done
done
print done
