import json,collections,sys
rows=[json.loads(l) for l in open(sys.argv[1])]
print('rows',len(rows),'exits',sum(1 for d in rows if d['op']=='EXIT'))
W=collections.defaultdict(lambda:[0,0])
for d in rows:
    if d['op']=='EXIT': continue
    wr=d['wrap'] if isinstance(d['wrap'],str) else ('wrap' if d['wrap'] else 'nowrap')
    kind='ascii' if 'ascii' in d['fixture'] else 'mixed'
    n=int(d['fixture'].split('_')[2].split('.')[0])
    c=1 if d.get('colour') else 0
    k=(kind,wr,c,d['op'],n)
    W[k][0]=max(W[k][0],d.get('p99',0)); W[k][1]=max(W[k][1],d.get('max',0))
    if 'warmup_ms' in d:
        kw=(kind,wr,c,d['op']+'_warm',n); W[kw][1]=max(W[kw][1],d['warmup_ms'])
ns=[1000,2000,3000,5000,7500,10000,20000]
ops=['type_long_mid','type_long_mid_warm','type_long_end','recolour_long_line','jump_to_long_line_cold','jump_to_long_line','scroll_along_long_line_cold','scroll_along_long_line']
for kind in ['ascii','mixed']:
  for wr in ['wrap','nowrap']:
    for c in [1,0]:
      print(f'\n{kind} {wr} colour={c}   ' + ' '.join(f'{n:>11}' for n in ns))
      for o in ops:
        if not any((kind,wr,c,o,n) in W for n in ns): continue
        print(f'{o:28}'+' '.join(f'{W[(kind,wr,c,o,n)][0]:5.1f}/{W[(kind,wr,c,o,n)][1]:5.1f}' for n in ns))
