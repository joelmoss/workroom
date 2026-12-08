# One long line of N UTF-16 units in the middle of ~2,000 ordinary lines.
import sys
out = sys.argv[1]
src = open(f'{out}/swift_1mb.swift', encoding='utf-8').read()
lines = src.split('\n')[:2000]
code = ' '.join(l.strip() for l in src.split('\n') if l.strip())
jp = '日本語のコメント 🚀 émigré Ελληνικά ✅ '
def utf16(s): return len(s.encode('utf-16-le')) // 2
for kind in ('ascii', 'mixed'):
    for n in (1_000, 2_000, 3_000, 5_000, 7_500, 10_000, 20_000, 50_000, 100_000, 250_000, 1_000_000):
        if kind == 'ascii':
            body = (code * (n // len(code) + 1))[:n]
        else:
            piece = ''
            i = 0
            while utf16(piece) < n:
                piece += code[i:i + 60] + ' // ' + jp
                i = (i + 60) % (len(code) - 60)
            body = piece
            while utf16(body) > n: body = body[:-1]
        doc = '\n'.join(lines[:1000] + [body] + lines[1000:]) + '\n'
        open(f'{out}/long_{kind}_{n}.swift', 'w', encoding='utf-8').write(doc)
