#!/bin/zsh
S=/private/tmp/claude-501/s/086852909381/scratchpad/spike
export SCROLL_STEPS=1500
B=$S/.build/release/EngineSpike
out=$S/results3.jsonl; : > $out
for rep in 1 2 3; do
for f in swift_1mb.swift nonascii_1mb.swift swift_8mb.swift; do
  for cfg in "tk2 wrap" "tk1 wrap" "tk1 nowrap" "cetv wrap" "cetv nowrap"; do
    perl -e 'alarm 200; exec @ARGV' $B ${=cfg[(w)1]} $S/fixtures/$f ${cfg[(w)2]} >> $out 2>/dev/null
  done
done
done
for f in swift_1mb.swift swift_8mb.swift; do
  for cfg in "tk2 wrap" "tk1 nowrap" "cetv wrap"; do
    NOGUTTER=1 perl -e 'alarm 200; exec @ARGV' $B ${cfg[(w)1]} $S/fixtures/$f ${cfg[(w)2]} >> $out 2>/dev/null
  done
done
print done
