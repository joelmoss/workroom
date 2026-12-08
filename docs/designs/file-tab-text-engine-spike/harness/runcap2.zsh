#!/bin/zsh
# Cut lengths 1,000 / 1,500 / 2,000 on huge lines, then the pass 5 workload (which types Return)
# on the 4 MB single-line file. Lazy text storage, colour at draw time. Three repeats.
S=${S:-$PWD}
B=$S/.build/release/EngineSpike
out=$S/results-cap2.jsonl; : > $out
export LAZY_STORAGE=1 PASS5=1
for rep in 1 2 3; do
  for cap in 1000 1500 2000; do
    for f in long_mixed_100000.swift long_mixed_1000000.swift long_ascii_1000000.swift minified_4mb.js; do
      for w in wrap nowrap; do
        LONGLINE=1 CAP=$cap perl -e 'alarm 120; exec @ARGV' $B cetv $S/fixtures/$f $w >> $out 2>/dev/null || print -r -- "{\"arm\":\"cetv\",\"fixture\":\"$f\",\"wrap\":\"$w\",\"cap\":$cap,\"op\":\"EXIT\"}" >> $out
      done
    done
  done
  for cap in 1000 2000; do
    for w in wrap nowrap; do
      SCROLL_STEPS=300 CAP=$cap perl -e 'alarm 300; exec @ARGV' $B cetv $S/fixtures/minified_4mb.js $w >> $out 2>/dev/null || print -r -- "{\"arm\":\"cetv\",\"fixture\":\"minified_4mb.js\",\"wrap\":\"$w\",\"cap\":$cap,\"pass\":5,\"op\":\"EXIT\"}" >> $out
    done
  done
done
print done
