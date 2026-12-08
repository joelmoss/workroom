#!/bin/zsh
# Pass 5: draw-time colour for TK1 and CETV (PASS5=1); STTextView with its own colour path,
# rendering attributes applied as text is exposed (PASS4=1). Three repeats.
S=${S:-$PWD}
B=$S/.build/release/EngineSpike
export SCROLL_STEPS=1500
out=$S/results5.jsonl; : > $out
for rep in 1 2 3; do
for f in swift_1mb.swift nonascii_1mb.swift swift_8mb.swift; do
  for arm in tk1 cetv stt; do
    for w in wrap nowrap; do
      if [[ $arm == stt ]]; then mode=(PASS4=1); else mode=(PASS5=1); fi
      env $mode perl -e 'alarm 300; exec @ARGV' $B $arm $S/fixtures/$f $w >> $out 2>/dev/null || print -r -- "{\"arm\":\"$arm\",\"fixture\":\"$f\",\"wrap\":\"$w\",\"op\":\"EXIT\",\"rep\":$rep}" >> $out
    done
  done
done
done
print done
