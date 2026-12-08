#!/bin/zsh
# Long-line pass B: CETV with the lazy text storage, no cap. Where does each operation cross its budget?
S=${S:-$PWD}
B=$S/.build/release/EngineSpike
out=$S/results-longline-lazy.jsonl; : > $out
export LONGLINE=1 LAZY_STORAGE=1
for rep in 1 2 3; do
for kind in ascii mixed; do
  for w in wrap nowrap; do
    for c in 1 0; do
      for n in 1000 2000 3000 5000 7500 10000 20000; do
        f=$S/fixtures/long_${kind}_$n.swift
        PASS5=$c perl -e 'alarm 120; exec @ARGV' $B cetv $f $w >> $out 2>/dev/null || print -r -- "{\"arm\":\"cetv\",\"fixture\":\"long_${kind}_$n.swift\",\"wrap\":\"$w\",\"colour\":$c,\"op\":\"EXIT\"}" >> $out
      done
    done
  done
done
done
print done
